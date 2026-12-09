-- SQL Server. Run against an ORP database with the shared access policies installed.
-- Preview by default. Set @Apply = 1 to reconcile the local TFO_DUBAI policy to this matrix.
-- London and local Dubai use the same Dubai/TFO workflows. Team access is set by policy.
IF @@TRANCOUNT <> 0
BEGIN
    -- Scope XACT_ABORT OFF to this error so the caller keeps its transaction and settings.
    EXEC sys.sp_executesql N'SET XACT_ABORT OFF;
        RAISERROR(N''Run the Dubai policy update outside an existing transaction.'', 16, 1);';
    RETURN;
END;

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Apply bit = 0;
DECLARE @RestoreImplicitTransactions bit = CASE WHEN (@@OPTIONS & 2) = 2 THEN 1 ELSE 0 END;
SET IMPLICIT_TRANSACTIONS OFF;

BEGIN TRY
    BEGIN TRANSACTION;

    DECLARE @PolicyId int;
    SELECT @PolicyId = Id
    FROM orp.AccessPolicies WITH (UPDLOCK, HOLDLOCK)
    WHERE Code = N'TFO_DUBAI';

    IF @PolicyId IS NULL
        THROW 51000, 'The TFO_DUBAI access policy is missing. Apply the ORP access policy migration first.', 1;

    IF EXISTS (
        SELECT 1
        FROM orp.UserRoles ur WITH (HOLDLOCK)
        JOIN orp.Branches b ON b.Id = ur.BranchId
        JOIN orp.Departments d ON d.Id = ur.DepartmentId
        WHERE ur.AccessPolicyId = @PolicyId AND (b.Name <> N'Dubai' OR d.Name <> N'TFO')
    )
        THROW 51000, 'TFO_DUBAI is also assigned outside Dubai/TFO. Resolve those assignments before editing this shared policy.', 1;

    DECLARE @Permissions table (Name nvarchar(100) PRIMARY KEY, RequiresConfirmationScope bit NOT NULL);
    INSERT INTO @Permissions VALUES
        (N'message.view', 0), (N'audit.view', 0),
        (N'message.assign', 1), (N'message.forward', 1), (N'workflow.manage', 1),
        (N'distribution-list.manage', 1), (N'review.bulk-approve', 1), (N'review.undo', 1),
        (N'review.level1', 1), (N'review.level2', 1);

    IF EXISTS (
        SELECT 1 FROM @Permissions required
        WHERE NOT EXISTS (SELECT 1 FROM orp.Permissions p WHERE p.Name = required.Name)
    )
        THROW 51000, 'The ORP permission catalog is missing a permission required by the Dubai policy.', 1;

    DECLARE @DesiredRules table (
        PermissionId int NOT NULL,
        Pattern nvarchar(100) COLLATE DATABASE_DEFAULT NOT NULL,
        Direction int NOT NULL,
        PRIMARY KEY (PermissionId, Pattern, Direction)
    );

    -- 1 is incoming and 2 is outgoing. ORP stores pacs.008 types with the MX prefix.
    INSERT INTO @DesiredRules
    SELECT p.Id, scope.Pattern, scope.Direction
    FROM (
        VALUES (N'MT4[0-9][0-9]', 1), (N'MT4[0-9][0-9]', 2),
               (N'MT7[0-9][0-9]', 1), (N'MT7[0-9][0-9]', 2),
               (N'MT101', 1), (N'MXpacs.008%', 1),
               (N'MT999', 1), (N'MT999', 2)
    ) scope(Pattern, Direction)
    CROSS JOIN @Permissions required
    JOIN orp.Permissions p ON p.Name = required.Name
    WHERE required.RequiresConfirmationScope = 0;

    INSERT INTO @DesiredRules
    SELECT p.Id, scope.Pattern, 1
    FROM (VALUES (N'MT700'), (N'MT701'), (N'MT707'), (N'MT710'), (N'MT760'), (N'MT767')) scope(Pattern)
    CROSS JOIN @Permissions required
    JOIN orp.Permissions p ON p.Name = required.Name;

    -- Reconcile the whole local policy because additional grants can override the intended view scope.
    DECLARE @Changes table (
        ChangeType nvarchar(6) NOT NULL,
        PermissionId int NOT NULL,
        Pattern nvarchar(100) COLLATE DATABASE_DEFAULT NOT NULL,
        Direction int NOT NULL,
        PRIMARY KEY (PermissionId, Pattern, Direction)
    );

    INSERT INTO @Changes
    SELECT CASE WHEN existing.PermissionId IS NULL THEN N'Insert'
                WHEN desired.PermissionId IS NULL THEN N'Delete'
                ELSE N'Update' END,
        COALESCE(desired.PermissionId, existing.PermissionId),
        COALESCE(desired.Pattern, existing.MessageTypePattern),
        COALESCE(desired.Direction, existing.Direction)
    FROM (SELECT PermissionId, MessageTypePattern, Direction, RequiresReference
          FROM orp.AccessPolicyRules WITH (UPDLOCK, HOLDLOCK) WHERE AccessPolicyId = @PolicyId) existing
    FULL OUTER JOIN @DesiredRules desired
        ON desired.PermissionId = existing.PermissionId
        AND desired.Pattern = existing.MessageTypePattern AND desired.Direction = existing.Direction
    WHERE existing.PermissionId IS NULL OR desired.PermissionId IS NULL OR existing.RequiresReference = 1;

    IF @Apply = 1 AND EXISTS (SELECT 1 FROM @Changes)
    BEGIN
        DELETE r
        FROM orp.AccessPolicyRules r
        JOIN @Changes c ON c.PermissionId = r.PermissionId AND c.Pattern = r.MessageTypePattern AND c.Direction = r.Direction
        WHERE r.AccessPolicyId = @PolicyId AND c.ChangeType = N'Delete';

        UPDATE r SET RequiresReference = 0
        FROM orp.AccessPolicyRules r
        JOIN @Changes c ON c.PermissionId = r.PermissionId AND c.Pattern = r.MessageTypePattern AND c.Direction = r.Direction
        WHERE r.AccessPolicyId = @PolicyId AND c.ChangeType = N'Update';

        INSERT INTO orp.AccessPolicyRules (AccessPolicyId, PermissionId, MessageTypePattern, Direction, RequiresReference)
        SELECT @PolicyId, PermissionId, Pattern, Direction, 0
        FROM @Changes WHERE ChangeType = N'Insert';

        -- Use the same effective permission check as access-policy edits in ORP.
        DECLARE @BlockedReviewId bigint;
        SELECT TOP (1) @BlockedReviewId = r.Id
        FROM orp.Reviews r WITH (HOLDLOCK)
        JOIN orp.Messages m WITH (HOLDLOCK) ON m.MessageId = r.MessageId
        JOIN orp.Users u WITH (HOLDLOCK) ON u.Id = r.ReviewerId
        WHERE r.Status = N'InProgress' AND u.IsGlobalAdministrator = 0
            AND EXISTS (
                SELECT 1
                FROM orp.UserRoles ur WITH (HOLDLOCK)
                JOIN orp.MessageDepartments md WITH (HOLDLOCK)
                    ON md.MessageId = m.MessageId AND md.DepartmentId = ur.DepartmentId AND md.CanProcess = 1
                WHERE ur.UserId = r.ReviewerId AND ur.BranchId = m.BranchId AND ur.AccessPolicyId = @PolicyId
                    AND (r.DepartmentId IS NULL OR r.DepartmentId = md.DepartmentId)
                    AND (m.ReviewDepartmentId IS NULL OR m.ReviewDepartmentId = md.DepartmentId)
            )
            AND NOT EXISTS (
                SELECT 1 FROM orp.MessageDepartments md WITH (HOLDLOCK)
                WHERE md.MessageId = m.MessageId AND md.CanProcess = 1
                    AND (r.DepartmentId IS NULL OR r.DepartmentId = md.DepartmentId)
                    AND (m.ReviewDepartmentId IS NULL OR m.ReviewDepartmentId = md.DepartmentId)
                    AND orp.RoleAllows(r.ReviewerId, m.MessageId, md.DepartmentId,
                        CASE r.Level WHEN 1 THEN N'review.level1' WHEN 2 THEN N'review.level2' ELSE N'review.level3' END) = 1
            )
        ORDER BY r.Id;

        IF @BlockedReviewId IS NOT NULL
        BEGIN
            DECLARE @ReviewError nvarchar(2048) =
                CONCAT(N'The Dubai policy change would prevent completion of active review ', @BlockedReviewId, N'.');
            THROW 51000, @ReviewError, 1;
        END;
    END;

    COMMIT TRANSACTION;

    SELECT @Apply AS ApplyMode, c.ChangeType, p.Name AS Permission, c.Pattern, c.Direction
    FROM @Changes c
    JOIN orp.Permissions p ON p.Id = c.PermissionId
    ORDER BY c.Direction, c.Pattern, p.Name;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    IF @RestoreImplicitTransactions = 1 SET IMPLICIT_TRANSACTIONS ON;
    THROW;
END CATCH;

IF @RestoreImplicitTransactions = 1 SET IMPLICIT_TRANSACTIONS ON;
