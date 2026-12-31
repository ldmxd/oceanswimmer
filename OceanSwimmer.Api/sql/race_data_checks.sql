USE [RaceResult]
GO

-- ============================================================================
-- Data checks. All read-only, so it's safe to run the whole file (it may take
-- a few minutes), or highlight one check. Worth running after a big load.
-- ============================================================================

-- ── 1. Races loaded twice ───────────────────────────────────────────────────
-- Same names with times within 1 second. A real duplicate matches most of the
-- field. A handful of matches between different years is coincidence.
SELECT SWM.raceid AS RaceIdA, DUP.raceid AS RaceIdB,
       COUNT(DISTINCT SWM.oceanswimsid) AS MatchingSwimmers,
       (SELECT COUNT(*) FROM dbo.OceanSwims AS OSW WHERE OSW.raceid = SWM.raceid) AS ResultsA,
       (SELECT COUNT(*) FROM dbo.OceanSwims AS OSW WHERE OSW.raceid = DUP.raceid) AS ResultsB,
       MIN(RAC.RaceDate) AS DateA, MIN(RCC.RaceDate) AS DateB,
       MIN(RAC.RaceDescription) AS RaceA, MIN(RCC.RaceDescription) AS RaceB
FROM dbo.OceanSwims AS SWM
JOIN dbo.OceanSwims AS DUP
  ON  DUP.Surname_Search  = SWM.Surname_Search
  AND DUP.Forename_Search = SWM.Forename_Search
  AND DUP.raceid > SWM.raceid
  AND ABS(DATEDIFF(second, SWM.RaceTime, DUP.RaceTime)) <= 1
JOIN dbo.Race AS RAC ON RAC.raceid = SWM.raceid
JOIN dbo.Race AS RCC ON RCC.raceid = DUP.raceid
WHERE ISNULL(RAC.IsVisible, 1) = 1
  AND ISNULL(RCC.IsVisible, 1) = 1
  AND SWM.RaceTime > '00:00:00'
GROUP BY SWM.raceid, DUP.raceid
HAVING COUNT(DISTINCT SWM.oceanswimsid) >= 5
ORDER BY MatchingSwimmers DESC;

-- ── 2. Hidden races with no visible copy ────────────────────────────────────
-- Possibly hidden by mistake. Known and fine: 30 and 221 (Coogee 2018 short
-- course).
SELECT RAC.raceid, RAC.RaceDate, RAC.RaceDescription, RAC.racetypeid,
       COUNT(*) AS Results, COUNT(HIT.Found) AS AlsoVisibleElsewhere
FROM dbo.Race AS RAC
JOIN dbo.OceanSwims AS SWM ON SWM.raceid = RAC.raceid
OUTER APPLY (
    SELECT TOP 1 1 AS Found
    FROM dbo.OceanSwims AS DUP
    JOIN dbo.Race AS RCC ON RCC.raceid = DUP.raceid
    WHERE DUP.Surname_Search = SWM.Surname_Search
      AND DUP.Forename_Search = SWM.Forename_Search
      AND ABS(DATEDIFF(second, SWM.RaceTime, DUP.RaceTime)) <= 1
      AND DUP.raceid <> SWM.raceid
      AND ISNULL(RCC.IsVisible, 1) = 1
) AS HIT
WHERE RAC.IsVisible = 0
GROUP BY RAC.raceid, RAC.RaceDate, RAC.RaceDescription, RAC.racetypeid
HAVING COUNT(HIT.Found) < COUNT(*) * 0.5
ORDER BY RAC.RaceDate;

-- ── 3. Races that may be cut off ────────────────────────────────────────────
-- Suspiciously round result counts. About 1 race in 50 is round by chance.
-- Reload needed (31 Dec 2026): 322, 323, 324 (Cole Classic 2026) and probably
-- 288, 289 (Big Swim 2003, 2002).
SELECT RAC.raceid, RAC.RaceDate, RAC.RaceDescription,
       COUNT(*) AS Results, MAX(SWM.OverallPosition) AS LastPosition,
       MAX(SWM.RaceTime) AS SlowestTime
FROM dbo.Race AS RAC
JOIN dbo.OceanSwims AS SWM ON SWM.raceid = RAC.raceid
WHERE ISNULL(RAC.IsVisible, 1) = 1
GROUP BY RAC.raceid, RAC.RaceDate, RAC.RaceDescription
HAVING COUNT(*) >= 100 AND COUNT(*) % 50 = 0
ORDER BY RAC.RaceDate DESC;

-- ── 4. Claims under a different name ────────────────────────────────────────
-- IsManualClaim = 1 was chosen deliberately. Typos and middle names are fine.
SELECT ARS.UserId, USR.SwimmerForename, USR.SwimmerSurname,
       SWM.Forename AS ClaimedForename, SWM.Surname AS ClaimedSurname,
       SWM.raceid, SWM.oceanswimsid, SWM.RaceDescription, SWM.RaceTime,
       ARS.IsManualClaim, ARS.ClaimedAt
FROM auth.AthleteResults AS ARS
JOIN auth.Users AS USR ON USR.UserId = ARS.UserId
JOIN dbo.OceanSwims AS SWM ON SWM.oceanswimsid = ARS.OceanSwimsId
WHERE UPPER(LTRIM(RTRIM(SWM.Surname)))  <> UPPER(LTRIM(RTRIM(USR.SwimmerSurname)))
   OR UPPER(LTRIM(RTRIM(SWM.Forename))) <> UPPER(LTRIM(RTRIM(USR.SwimmerForename)))
ORDER BY ARS.UserId, SWM.raceid;
GO
