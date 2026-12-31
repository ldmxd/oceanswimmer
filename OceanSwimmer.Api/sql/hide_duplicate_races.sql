USE [RaceResult]
GO

-- ============================================================================
-- Hide races that were loaded twice (31 Dec 2026).
--
-- Covers 71 pairs: 50 with the same RaceDate, and 21 where one copy had the
-- wrong date (the copy with the right date is kept). For each pair:
--   1. Claims on the copy being hidden move to the same swimmer's row (same
--      name, time within 1 second) in the copy we keep. If the user claimed both copies,
--      the duplicate claim is removed, keeping its A Race flag.
--   2. The duplicate gets IsVisible = 0. No races or results are deleted.
--
-- Where the dates agree, the event organiser's version is kept, unless the
-- other copy has over 2% more results, in which case the fuller one is kept.
--
-- It also makes 8 Coogee races visible again. They hold the real November 2012,
-- 2015 and 2017 results, and were hidden because April's results had been
-- loaded a second time under the November date.
--
-- A pair is HELD (left completely alone) if fewer than 80% of the smaller
-- copy's results match, or if any claim can't be moved safely.
--
-- HOW TO RUN
--   1. Run as is. With @Commit = 0 it only reads: no table is changed.
--   2. Check all three result grids.
--   3. Back up, set @Commit = 1 and run again. Everything saves together, or
--      nothing does if there's an error.
--
-- Before changing anything it copies the affected claims and race IDs to
-- dbo.DuplicateRaceFix_Claims and dbo.DuplicateRaceFix_Races. The UNDO script
-- at the bottom of this file uses them.
-- ============================================================================

DECLARE @Commit bit = 0;

SET NOCOUNT ON;
SET XACT_ABORT ON;

DROP TABLE IF EXISTS #Pairs, #Match, #Claims;

CREATE TABLE #Pairs (
    KeepRaceId  int NOT NULL,
    HideRaceId  int NOT NULL,
    KeepResults int NULL,
    HideResults int NULL,
    Matching    int NULL,
    AllowSwap   bit NOT NULL DEFAULT 1,   -- 0 = dates differ, so never swap copies
    Outcome     varchar(60) NOT NULL DEFAULT 'HIDE'
);

INSERT INTO #Pairs (KeepRaceId, HideRaceId) VALUES
    (548, 777),  (161, 700),  (285, 716),  (321, 1202), (142, 1366),
    (537, 1066), (282, 825),  (286, 675),  (283, 792),  (163, 622),
    (251, 745),  (253, 697),  (535, 1258), (162, 661),  (533, 1343),
    (377, 947),  (375, 1110), (256, 620),  (391, 1406), (395, 1044),
    (284, 757),  (357, 939),  (353, 1100), (355, 1022), (351, 1211),
    (182, 927),  (257, 621),  (188, 783),  (184, 864),  (175, 1278),
    (179, 1089), (536, 1259), (534, 1342), (372, 1383), (173, 1365),
    (177, 1203), (247, 817),
    (1468, 1026), (1462, 821), (1469, 1025), (1463, 822), (1477, 1368),
    (344, 16),    (1506, 1207), (1505, 847), (491, 13),   (345, 17),
    (370, 9),     (1507, 1208), (1466, 713);

-- Dates disagree: the first race in each pair has the right date
INSERT INTO #Pairs (KeepRaceId, HideRaceId, AllowSwap) VALUES
    (160, 748, 0),                                      -- Bondi to Bronte, Sun 7 Dec 2008
    (791, 380, 0),                                      -- Warriewood to Mona Vale, Sun 24 Jan 2010
    (824, 379, 0),                                      -- Warriewood to Mona Vale, Sun 23 Jan 2011
    (877, 378, 0),                                      -- Warriewood to Mona Vale, Sun 22 Jan 2012
    (912, 241, 0),  (911, 240, 0),                      -- Coogee, 15 Apr 2012
    (1084, 235, 0), (1083, 234, 0), (1082, 236, 0),     -- Coogee, 23 Nov 2014
    (1170, 229, 0), (1171, 228, 0), (1172, 230, 0),     -- Coogee, 12 Apr 2015
    (1253, 226, 0), (1252, 225, 0), (1251, 227, 0),     -- Coogee, 10 Apr 2016
    (1317, 223, 0), (1318, 222, 0), (1319, 224, 0),     -- Coogee, 9 Apr 2017
    (1370, 117, 0), (1371, 116, 0), (1369, 118, 0);     -- Vladswim, Sat 16 Dec 2017

-- Real November Coogee results that were hidden by mistake
DROP TABLE IF EXISTS #Unhide;
CREATE TABLE #Unhide (RaceId int NOT NULL);
INSERT INTO #Unhide (RaceId) VALUES
    (925), (926),              -- 25 Nov 2012
    (1199), (1200), (1201),    -- 29 Nov 2015
    (1361), (1362), (1363);    -- 26 Nov 2017

-- ── Which copy to keep ──────────────────────────────────────────────────────
UPDATE PRS
SET KeepResults = (SELECT COUNT(*) FROM dbo.OceanSwims AS SWM WHERE SWM.raceid = PRS.KeepRaceId),
    HideResults = (SELECT COUNT(*) FROM dbo.OceanSwims AS SWM WHERE SWM.raceid = PRS.HideRaceId)
FROM #Pairs AS PRS;

UPDATE #Pairs
SET KeepRaceId  = HideRaceId,  HideRaceId  = KeepRaceId,
    KeepResults = HideResults, HideResults = KeepResults
WHERE AllowSwap = 1 AND HideResults > KeepResults * 1.02;

-- ── Match each result to the same swimmer in the kept copy ──────────────────
-- Some copies round times differently, so allow 1 second and take the closest.
SELECT CND.HideRaceId, CND.HideSwimId, CND.KeepSwimId
INTO #Match
FROM (
    SELECT PRS.HideRaceId, SWM.oceanswimsid AS HideSwimId, DUP.oceanswimsid AS KeepSwimId,
           ROW_NUMBER() OVER (PARTITION BY SWM.oceanswimsid
                              ORDER BY ABS(DATEDIFF(second, SWM.RaceTime, DUP.RaceTime)), DUP.oceanswimsid) AS Pick
    FROM #Pairs AS PRS
    JOIN dbo.OceanSwims AS SWM ON SWM.raceid = PRS.HideRaceId
    JOIN dbo.OceanSwims AS DUP
      ON  DUP.raceid          = PRS.KeepRaceId
      AND DUP.Surname_Search  = SWM.Surname_Search
      AND DUP.Forename_Search = SWM.Forename_Search
      AND ABS(DATEDIFF(second, SWM.RaceTime, DUP.RaceTime)) <= 1
) AS CND
WHERE CND.Pick = 1;

UPDATE PRS
SET Matching = (SELECT COUNT(*) FROM #Match AS MTC WHERE MTC.HideRaceId = PRS.HideRaceId)
FROM #Pairs AS PRS;

UPDATE #Pairs
SET Outcome = 'HELD: too few matching results'
WHERE Matching < 0.8 * CASE WHEN KeepResults < HideResults THEN KeepResults ELSE HideResults END;

-- Already dealt with, so the script can safely be run again
UPDATE PRS
SET Outcome = 'SKIPPED: one copy is already hidden'
FROM #Pairs AS PRS
WHERE EXISTS (SELECT 1 FROM dbo.Race AS RAC
              WHERE RAC.raceid IN (PRS.KeepRaceId, PRS.HideRaceId) AND RAC.IsVisible = 0);

-- ── What to do with each claim on a copy being hidden ───────────────────────
SELECT ARS.AthleteResultId, ARS.UserId, ARS.IsARace,
       PRS.KeepRaceId, PRS.HideRaceId,
       ARS.OceanSwimsId AS HideSwimId, MTC.KeepSwimId,
       CASE
           WHEN MTC.KeepSwimId IS NULL                THEN 'REVIEW: no matching result'
           WHEN CLM.OceanSwimsId IS NULL              THEN 'MOVE'
           WHEN CLM.OceanSwimsId = MTC.KeepSwimId     THEN 'REMOVE DUPLICATE'
           ELSE 'REVIEW: claimed a different result in the kept race'
       END AS ClaimAction
INTO #Claims
FROM #Pairs AS PRS
JOIN dbo.OceanSwims AS SWM ON SWM.raceid = PRS.HideRaceId
JOIN auth.AthleteResults AS ARS ON ARS.OceanSwimsId = SWM.oceanswimsid
LEFT JOIN #Match AS MTC
  ON  MTC.HideRaceId = PRS.HideRaceId AND MTC.HideSwimId = SWM.oceanswimsid
OUTER APPLY (
    SELECT TOP 1 KPT.OceanSwimsId
    FROM auth.AthleteResults AS KPT
    JOIN dbo.OceanSwims AS OSW ON OSW.oceanswimsid = KPT.OceanSwimsId
    WHERE KPT.UserId = ARS.UserId AND OSW.raceid = PRS.KeepRaceId
    ORDER BY CASE WHEN KPT.OceanSwimsId = MTC.KeepSwimId THEN 0 ELSE 1 END
) AS CLM
WHERE PRS.Outcome = 'HIDE';

UPDATE PRS
SET Outcome = 'HELD: a claim needs review'
FROM #Pairs AS PRS
WHERE PRS.Outcome = 'HIDE'
  AND EXISTS (SELECT 1 FROM #Claims AS CLA
              WHERE CLA.HideRaceId = PRS.HideRaceId AND CLA.ClaimAction LIKE 'REVIEW%');

-- ── Report ──────────────────────────────────────────────────────────────────
SELECT PRS.Outcome, PRS.KeepRaceId, KEP.RaceDescription AS KeepRace, PRS.KeepResults,
       PRS.HideRaceId, HID.RaceDescription AS HideRace, PRS.HideResults, PRS.Matching,
       KEP.CanonicalRaceName AS KeepCanonical, HID.CanonicalRaceName AS HideCanonical,
       (SELECT COUNT(*) FROM #Claims AS CLA WHERE CLA.HideRaceId = PRS.HideRaceId) AS ClaimsAffected
FROM #Pairs AS PRS
JOIN dbo.Race AS KEP ON KEP.raceid = PRS.KeepRaceId
JOIN dbo.Race AS HID ON HID.raceid = PRS.HideRaceId
ORDER BY PRS.Outcome, PRS.KeepRaceId;

SELECT CLA.ClaimAction, PRS.Outcome, USR.Email, CLA.HideRaceId, CLA.KeepRaceId,
       SWM.Forename, SWM.Surname, SWM.RaceTime, CLA.HideSwimId, CLA.KeepSwimId
FROM #Claims AS CLA
JOIN #Pairs AS PRS ON PRS.HideRaceId = CLA.HideRaceId
JOIN auth.Users AS USR ON USR.UserId = CLA.UserId
JOIN dbo.OceanSwims AS SWM ON SWM.oceanswimsid = CLA.HideSwimId
ORDER BY CLA.ClaimAction, USR.Email, CLA.HideRaceId;

SELECT 'MAKE VISIBLE' AS Outcome, RAC.raceid, RAC.RaceDate, RAC.RaceDescription, RAC.IsVisible AS VisibleBefore
FROM #Unhide AS UNH
JOIN dbo.Race AS RAC ON RAC.raceid = UNH.RaceId
WHERE RAC.IsVisible = 0
ORDER BY RAC.RaceDate, RAC.raceid;

-- ── Make the changes (only when @Commit = 1) ────────────────────────────────
IF @Commit = 1
BEGIN
    BEGIN TRAN;

    -- Snapshot for the undo script
    IF OBJECT_ID('dbo.DuplicateRaceFix_Claims') IS NULL
        CREATE TABLE dbo.DuplicateRaceFix_Claims (
            AthleteResultId int NOT NULL, UserId int NOT NULL, ClaimedAt datetime2 NULL,
            IsARace bit NOT NULL, IsManualClaim bit NOT NULL,
            HideSwimId int NOT NULL, KeepSwimId int NOT NULL,
            ClaimAction varchar(60) NOT NULL, ChangedAt datetime2 NOT NULL DEFAULT SYSDATETIME());

    IF OBJECT_ID('dbo.DuplicateRaceFix_Races') IS NULL
        CREATE TABLE dbo.DuplicateRaceFix_Races (
            RaceId int NOT NULL, KeepRaceId int NULL, OldIsVisible bit NULL,
            ChangedAt datetime2 NOT NULL DEFAULT SYSDATETIME());

    INSERT INTO dbo.DuplicateRaceFix_Claims
        (AthleteResultId, UserId, ClaimedAt, IsARace, IsManualClaim, HideSwimId, KeepSwimId, ClaimAction)
    SELECT ARS.AthleteResultId, ARS.UserId, ARS.ClaimedAt, ISNULL(ARS.IsARace, 0), ISNULL(ARS.IsManualClaim, 0),
           CLA.HideSwimId, CLA.KeepSwimId, CLA.ClaimAction
    FROM #Claims AS CLA
    JOIN #Pairs AS PRS ON PRS.HideRaceId = CLA.HideRaceId
    JOIN auth.AthleteResults AS ARS ON ARS.AthleteResultId = CLA.AthleteResultId
    WHERE PRS.Outcome = 'HIDE';

    INSERT INTO dbo.DuplicateRaceFix_Races (RaceId, KeepRaceId, OldIsVisible)
    SELECT PRS.HideRaceId, PRS.KeepRaceId, RAC.IsVisible
    FROM #Pairs AS PRS
    JOIN dbo.Race AS RAC ON RAC.raceid = PRS.HideRaceId
    WHERE PRS.Outcome = 'HIDE'
    UNION ALL
    SELECT RAC.raceid, NULL, RAC.IsVisible
    FROM #Unhide AS UNH
    JOIN dbo.Race AS RAC ON RAC.raceid = UNH.RaceId
    WHERE RAC.IsVisible = 0;

    -- Keep the A Race flag when removing a duplicate claim
    UPDATE ARS
    SET IsARace = 1
    FROM auth.AthleteResults AS ARS
    JOIN #Claims AS CLA ON CLA.UserId = ARS.UserId AND CLA.KeepSwimId = ARS.OceanSwimsId
    JOIN #Pairs  AS PRS ON PRS.HideRaceId = CLA.HideRaceId
    WHERE PRS.Outcome = 'HIDE' AND CLA.ClaimAction = 'REMOVE DUPLICATE' AND CLA.IsARace = 1;

    DELETE ARS
    FROM auth.AthleteResults AS ARS
    JOIN #Claims AS CLA ON CLA.AthleteResultId = ARS.AthleteResultId
    JOIN #Pairs  AS PRS ON PRS.HideRaceId = CLA.HideRaceId
    WHERE PRS.Outcome = 'HIDE' AND CLA.ClaimAction = 'REMOVE DUPLICATE';

    UPDATE ARS
    SET OceanSwimsId = CLA.KeepSwimId
    FROM auth.AthleteResults AS ARS
    JOIN #Claims AS CLA ON CLA.AthleteResultId = ARS.AthleteResultId
    JOIN #Pairs  AS PRS ON PRS.HideRaceId = CLA.HideRaceId
    WHERE PRS.Outcome = 'HIDE' AND CLA.ClaimAction = 'MOVE';

    UPDATE RAC
    SET IsVisible = 0
    FROM dbo.Race AS RAC
    JOIN #Pairs AS PRS ON PRS.HideRaceId = RAC.raceid
    WHERE PRS.Outcome = 'HIDE';

    UPDATE RAC
    SET IsVisible = 1
    FROM dbo.Race AS RAC
    JOIN #Unhide AS UNH ON UNH.RaceId = RAC.raceid
    WHERE RAC.IsVisible = 0;

    COMMIT;

    EXEC dbo.sp_PopulateLeaderboards;
    EXEC dbo.sp_PopulatePodiumLeaderboards;
    PRINT 'DONE: changes saved and leaderboards rebuilt.';
END
ELSE
    PRINT 'PREVIEW ONLY: nothing was changed. Set @Commit = 1 to save.';
GO

/* ============================================================================
   UNDO: only if something went wrong. Select from SET XACT_ABORT down to the last
   EXEC and run it.

SET XACT_ABORT ON;
BEGIN TRAN;

UPDATE RAC
SET IsVisible = DRR.OldIsVisible
FROM dbo.Race AS RAC
JOIN dbo.DuplicateRaceFix_Races AS DRR ON DRR.RaceId = RAC.raceid;

UPDATE ARS
SET OceanSwimsId = DRC.HideSwimId
FROM auth.AthleteResults AS ARS
JOIN dbo.DuplicateRaceFix_Claims AS DRC ON DRC.AthleteResultId = ARS.AthleteResultId
WHERE DRC.ClaimAction = 'MOVE' AND ARS.OceanSwimsId = DRC.KeepSwimId;

INSERT INTO auth.AthleteResults (UserId, OceanSwimsId, ClaimedAt, IsARace, IsManualClaim)
SELECT DRC.UserId, DRC.HideSwimId, DRC.ClaimedAt, DRC.IsARace, DRC.IsManualClaim
FROM dbo.DuplicateRaceFix_Claims AS DRC
JOIN auth.Users AS USR ON USR.UserId = DRC.UserId
WHERE DRC.ClaimAction = 'REMOVE DUPLICATE'
  AND NOT EXISTS (SELECT 1 FROM auth.AthleteResults AS ARS
                  WHERE ARS.UserId = DRC.UserId AND ARS.OceanSwimsId = DRC.HideSwimId);

DROP TABLE dbo.DuplicateRaceFix_Claims, dbo.DuplicateRaceFix_Races;
COMMIT;

EXEC dbo.sp_PopulateLeaderboards;
EXEC dbo.sp_PopulatePodiumLeaderboards;
============================================================================ */
