USE [RaceResult]
GO

-- ============================================================================
-- Who gets the monthly unclaimed-results email, and which results it lists.
-- One row per opted-in, verified user x result under their name that:
--   * is in a visible race
--   * was loaded since their last email (or since they opted in)
--   * nobody has claimed
--   * isn't in a race where they've already claimed another result
--
-- Used by Services/UnclaimedResultsNotifier.cs. Same view as
-- C:\Git\FarmResults\Notify_unclaimed.sql, so keep the two in step.
-- ============================================================================
CREATE OR ALTER VIEW dbo.vw_Notify_UnclaimedResults
AS
SELECT
    USR.UserId, USR.Email, USR.SwimmerForename, USR.SwimmerSurname, USR.NotifyLastSentAt,
    SWM.oceanswimsid AS OceanSwimsId, SWM.raceid AS RaceId, SWM.RaceDescription,
    SWM.RaceTime, SWM.OverallPosition, SWM.Category, SWM.datecreated AS LoadedAt,
    CASE WHEN USR.NotifyLastSentAt IS NULL OR SWM.datecreated > USR.NotifyLastSentAt
         THEN 1 ELSE 0 END AS IsNewSinceLastEmail
FROM auth.Users AS USR
JOIN dbo.OceanSwims AS SWM
  ON  SWM.Surname_Search  = UPPER(LTRIM(RTRIM(USR.SwimmerSurname)))
  AND SWM.Forename_Search = UPPER(LTRIM(RTRIM(USR.SwimmerForename)))
JOIN dbo.Race AS RAC
  ON  RAC.raceid = SWM.raceid
WHERE USR.NotifyUnclaimedResults = 1
  AND USR.EmailVerified = 1
  AND ISNULL(RAC.IsVisible, 1) = 1
  AND SWM.datecreated > COALESCE(USR.NotifyLastSentAt, USR.NotifyOptedInAt, USR.CreatedAt)
  AND NOT EXISTS (SELECT 1 FROM auth.AthleteResults AS ARS
                  WHERE ARS.OceanSwimsId = SWM.oceanswimsid)
  AND NOT EXISTS (SELECT 1 FROM auth.AthleteResults AS ARS
                  JOIN dbo.OceanSwims AS OSW ON OSW.oceanswimsid = ARS.OceanSwimsId
                  WHERE ARS.UserId = USR.UserId
                    AND OSW.raceid = SWM.raceid);
GO
