USE [RaceResult]
GO

-- ============================================================================
-- Email test, step 2: put test user 9 back how they were before
-- notify_test_1_setup.sql, and remove anything claimed on Euan Liney's swims
-- while testing.
-- ============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

IF OBJECT_ID('dbo.NotifyTest_SavedUser') IS NULL
BEGIN
    ;THROW 50000, 'Nothing to restore: notify_test_1_setup.sql has not been run.', 1;
END;

BEGIN TRAN;

UPDATE USR
SET NotifyUnclaimedResults = NTU.NotifyUnclaimedResults,
    NotifyOptedInAt        = NTU.NotifyOptedInAt,
    NotifyLastSentAt       = NTU.NotifyLastSentAt,
    SwimmerForename        = 'Mark',
    SwimmerSurname         = 'DRINKWATER'
FROM auth.Users AS USR
JOIN dbo.NotifyTest_SavedUser AS NTU ON NTU.UserId = USR.UserId;

DELETE ARS
FROM auth.AthleteResults AS ARS
JOIN dbo.OceanSwims AS SWM ON SWM.oceanswimsid = ARS.OceanSwimsId
WHERE ARS.UserId = 9
  AND SWM.Forename_Search = 'EUAN' AND SWM.Surname_Search = 'LINEY';

DELETE FROM auth.NotMyResults WHERE UserId = 9;

DROP TABLE dbo.NotifyTest_SavedUser;

COMMIT;

SELECT USR.UserId, USR.Email, USR.SwimmerForename, USR.SwimmerSurname, USR.NotifyUnclaimedResults, USR.NotifyOptedInAt, USR.NotifyLastSentAt
FROM auth.Users AS USR
WHERE USR.UserId = 9;
GO
