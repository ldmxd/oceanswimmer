USE [RaceResult]
GO

-- ============================================================================
-- Email test, step 1: give test user 9 something to be emailed about.
-- Saves their current settings, then backdates their opt-in so older results
-- count as new.
--
-- Mark Drinkwater's swims are all claimed by other accounts, so the test
-- borrows Euan Liney's name. User 9's claims on his swims are removed here
-- (they were left over from earlier testing) and are not put back.
-- Run notify_test_2_restore.sql when you've finished testing.
--
-- Safe to run again, e.g. after testing Unsubscribe or a real send. The saved
-- settings are always the original ones.
-- ============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

IF NOT EXISTS (SELECT 1 FROM auth.Users AS USR WHERE USR.UserId = 9 AND USR.Email LIKE '%+test%')
BEGIN
    ;THROW 50000, 'User 9 is not a +test address. Stopped, nothing changed.', 1;
END;

-- The original settings can only be saved before they've been changed
IF OBJECT_ID('dbo.NotifyTest_SavedUser') IS NULL
   AND EXISTS (SELECT 1 FROM auth.Users AS USR WHERE USR.UserId = 9 AND USR.NotifyOptedInAt = '2020-01-01')
BEGIN
    ;THROW 50000, 'User 9 is already backdated but the original settings were not saved. Put them back by hand first.', 1;
END;

BEGIN TRAN;

IF OBJECT_ID('dbo.NotifyTest_SavedUser') IS NULL
    SELECT USR.UserId, USR.NotifyUnclaimedResults, USR.NotifyOptedInAt, USR.NotifyLastSentAt
    INTO dbo.NotifyTest_SavedUser
    FROM auth.Users AS USR
    WHERE USR.UserId = 9;

UPDATE auth.Users
SET NotifyUnclaimedResults = 1, NotifyOptedInAt = '2020-01-01', NotifyLastSentAt = NULL,
    SwimmerForename = 'Euan', SwimmerSurname = 'LINEY'
WHERE UserId = 9;

DELETE ARS
FROM auth.AthleteResults AS ARS
JOIN dbo.OceanSwims AS SWM ON SWM.oceanswimsid = ARS.OceanSwimsId
WHERE ARS.UserId = 9
  AND SWM.Forename_Search = 'EUAN' AND SWM.Surname_Search = 'LINEY';

DELETE FROM auth.NotMyResults WHERE UserId = 9;

COMMIT;

-- What user 9 will be emailed about
SELECT NUR.*
FROM dbo.vw_Notify_UnclaimedResults AS NUR
WHERE NUR.UserId = 9;
GO
