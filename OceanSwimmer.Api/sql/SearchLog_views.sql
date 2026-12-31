USE [RaceResult]
GO

-- ============================================================================
-- Faster versions of vw_SearchLog_Classified and vw_SearchVolume_ByMonth.
-- Same columns, same bot rules, same numbers.
--
-- What changed:
--   * Browser names are lower-cased and matched with a binary collation, which
--     is far quicker than case-insensitive matching.
--   * The monthly view works out Human / Bot / Local once per search, then adds
--     up, instead of possibly repeating the test for every total.
--
-- HOW TO RUN: run the whole file. It compares old and new results, and only
-- keeps the new views if they match. Otherwise the old ones stay.
--
-- These replace the views in C:\Git\FarmResults\SearchLog_views.sql. Update that
-- file too, or running it again will bring the slow versions back.
-- ============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;

DROP TABLE IF EXISTS #OldRows, #OldMonths, #Timing;

CREATE TABLE #Timing (OldMs int NULL, StartedAt datetime2 NOT NULL);
INSERT INTO #Timing (StartedAt) VALUES (SYSDATETIME());

SELECT SVM.* INTO #OldMonths FROM dbo.vw_SearchVolume_ByMonth AS SVM;

UPDATE #Timing SET OldMs = DATEDIFF(millisecond, StartedAt, SYSDATETIME());

SELECT SLC.LogId, SLC.TrafficType INTO #OldRows FROM dbo.vw_SearchLog_Classified AS SLC;

BEGIN TRAN;
GO

-- 1. Every search, tagged Human / Bot / Local.
--    Bot   = crawler user agents (Googlebot, AdsBot, spiders, headless browsers,
--            scripts), disguised scrapers (bare "Mozilla/5.0", "(research)",
--            Chrome < 100) or Google / Meta infrastructure IP ranges.
--    Local = localhost (::1 / 127.0.0.1), i.e. your own testing.
--    Patterns must be lower case: the match is case-sensitive on lower-cased text.
CREATE OR ALTER VIEW dbo.vw_SearchLog_Classified
AS
SELECT
    SLG.LogId, SLG.UserId, SLG.SearchType, SLG.Forename, SLG.Surname, SLG.Race, SLG.RaceId,
    SLG.Category, SLG.Gender, SLG.Page, SLG.PageSize, SLG.ResultCount,
    SLG.IpAddress, SLG.UserAgent, SLG.LoggedAt, SLG.Url,
    CASE
        WHEN SLG.IpAddress IN ('::1', '127.0.0.1') THEN 'Local'
        WHEN SLG.UserAgent IS NULL OR LTRIM(RTRIM(SLG.UserAgent)) = ''
          OR LOW.Agent LIKE '%bot%'
          OR LOW.Agent LIKE '%crawl%'
          OR LOW.Agent LIKE '%spider%'
          OR LOW.Agent LIKE '%slurp%'
          OR LOW.Agent LIKE '%headless%'
          OR LOW.Agent LIKE '%lighthouse%'
          OR LOW.Agent LIKE '%facebookexternalhit%'
          OR LOW.Agent LIKE '%python%'
          OR LOW.Agent LIKE '%curl%'
          OR LOW.Agent LIKE '%wget%'
          OR LOW.Agent LIKE '%scrapy%'
          OR LOW.Agent LIKE '%go-http%'
          OR LOW.Agent LIKE '%okhttp%'
          OR LOW.Agent LIKE '%axios%'
          OR LOW.Agent LIKE '%node-fetch%'
          OR LOW.Agent LIKE '%httpclient%'
          OR LOW.Agent LIKE '%research%'
          -- Bare "Mozilla/5.0" (no platform in brackets) -- real browsers always send one.
          OR LOW.Agent NOT LIKE '%(%'
          -- Stale Chrome (version < 100, i.e. 2022 or older): scrapers hard-code old UAs,
          -- real Chrome auto-updates (150+ by late 2026).
          OR LOW.Agent LIKE '%chrome/[1-9].%'
          OR LOW.Agent LIKE '%chrome/[1-9][0-9].%'
          -- Google infrastructure (Googlebot, AdsBot, Google proxies/fetchers that send
          -- normal browser UAs -- e.g. July 2026 spike from 66.102 / 74.125)
          OR LOW.Ip LIKE '66.249.%'
          OR LOW.Ip LIKE '66.102.%'
          OR LOW.Ip LIKE '74.125.%'
          OR LOW.Ip LIKE '72.14.%'
          -- Meta crawlers (normally caught by UA too)
          OR LOW.Ip LIKE '2a03:2880:%'
          OR LOW.Ip LIKE '57.141.0.%'
            THEN 'Bot'
        ELSE 'Human'
    END AS TrafficType
FROM dbo.SearchLog AS SLG
CROSS APPLY (SELECT LOWER(SLG.UserAgent) COLLATE Latin1_General_BIN2 AS Agent,
                    LOWER(SLG.IpAddress) COLLATE Latin1_General_BIN2 AS Ip) AS LOW;
GO

-- 2. Search volume by month. Human columns exclude bots and local testing.
CREATE OR ALTER VIEW dbo.vw_SearchVolume_ByMonth
AS
SELECT
    GRP.[Month],
    SUM(CASE WHEN GRP.TrafficType = 'Human' THEN GRP.Searches ELSE 0 END)    AS HumanSearches,
    COUNT(DISTINCT CASE WHEN GRP.TrafficType = 'Human' THEN GRP.IpAddress END) AS HumanVisitors,   -- distinct IPs
    SUM(CASE WHEN GRP.TrafficType = 'Human' AND GRP.UserId IS NOT NULL
             THEN GRP.Searches ELSE 0 END)                                   AS LoggedInSearches,
    COUNT(DISTINCT CASE WHEN GRP.TrafficType = 'Human' THEN GRP.UserId END)  AS LoggedInUsers,
    SUM(CASE WHEN GRP.TrafficType = 'Bot'   THEN GRP.Searches ELSE 0 END)    AS BotSearches,
    SUM(CASE WHEN GRP.TrafficType = 'Local' THEN GRP.Searches ELSE 0 END)    AS LocalSearches,
    SUM(GRP.Searches)                                                        AS TotalLogged
FROM (
    SELECT DATEFROMPARTS(YEAR(SLC.LoggedAt), MONTH(SLC.LoggedAt), 1) AS [Month],
           SLC.TrafficType, SLC.IpAddress, SLC.UserId, COUNT(*) AS Searches
    FROM dbo.vw_SearchLog_Classified AS SLC
    GROUP BY DATEFROMPARTS(YEAR(SLC.LoggedAt), MONTH(SLC.LoggedAt), 1),
             SLC.TrafficType, SLC.IpAddress, SLC.UserId
) AS GRP
GROUP BY GRP.[Month];
GO

-- 3. Compare, then keep or undo
SET NOCOUNT ON;

IF @@TRANCOUNT = 0
    PRINT 'STOPPED: there was an error above. The old views are still in place.';
ELSE
BEGIN
    DECLARE @started datetime2 = SYSDATETIME(), @newMs int, @rowDiffs int, @monthDiffs int;

    SELECT SVM.* INTO #NewMonths FROM dbo.vw_SearchVolume_ByMonth AS SVM;
    SET @newMs = DATEDIFF(millisecond, @started, SYSDATETIME());

    SELECT @rowDiffs = COUNT(*)
    FROM #OldRows AS OLD
    JOIN dbo.vw_SearchLog_Classified AS SLC ON SLC.LogId = OLD.LogId
    WHERE SLC.TrafficType <> OLD.TrafficType;

    -- Finished months only: someone may have searched while this was running
    SELECT @monthDiffs = COUNT(*)
    FROM (
        (SELECT * FROM #OldMonths EXCEPT SELECT * FROM #NewMonths)
        UNION ALL
        (SELECT * FROM #NewMonths EXCEPT SELECT * FROM #OldMonths)
    ) AS DIF
    WHERE DIF.[Month] < DATEFROMPARTS(YEAR(SYSUTCDATETIME()), MONTH(SYSUTCDATETIME()), 1);

    SELECT TMG.OldMs AS OldMilliseconds, @newMs AS NewMilliseconds,
           @rowDiffs AS SearchesTaggedDifferently, @monthDiffs AS MonthsThatDiffer
    FROM #Timing AS TMG;

    IF @rowDiffs = 0 AND @monthDiffs = 0
    BEGIN
        COMMIT;
        PRINT 'DONE: results match, new views saved.';
    END
    ELSE
    BEGIN
        ROLLBACK;
        PRINT 'NOT SAVED: results differ, old views kept.';
    END
END
GO
