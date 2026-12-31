-- ============================================================
-- Migration: monthly unclaimed-results email.
--
-- auth.NotMyResults
--     Results a member said belong to someone else with the same
--     name ("Not me"). They're left out of every future email.
--
-- auth.NotificationEmails
--     One row per email (or dry run).
--     Period      'yyyy-MM' for the monthly job, NULL for a manual
--                 send from /admin/notify.
--     Status      DryRun  = would have been sent
--                 Sending = handed to Resend, outcome not known yet.
--                           A row stuck here is never retried, so
--                           nobody gets the same email twice.
--                 Sent / Failed
--     TokenHash   SHA-256 of the token in the email's links. The
--                 token itself is never stored.
--
-- auth.NotificationEmailResults
--     The results listed in each email. An emailed link can only
--     act on these.
--
-- All three clean up automatically when an account is deleted.
--
-- Requires dbo.vw_Notify_UnclaimedResults
-- (C:\Git\FarmResults\Notify_unclaimed.sql).
-- Run once against your RaceResult database, BEFORE deploying.
-- ============================================================

USE [RaceResult];
GO

CREATE TABLE auth.NotMyResults (
    UserId       int       NOT NULL,
    OceanSwimsId int       NOT NULL,
    CreatedAt    datetime2 NOT NULL CONSTRAINT DF_NotMyResults_CreatedAt DEFAULT SYSDATETIME(),
    CONSTRAINT PK_NotMyResults PRIMARY KEY (UserId, OceanSwimsId),
    CONSTRAINT FK_NotMyResults_Users FOREIGN KEY (UserId)
        REFERENCES auth.Users (UserId) ON DELETE CASCADE
);
GO

CREATE TABLE auth.NotificationEmails (
    NotificationId int            IDENTITY(1,1) NOT NULL CONSTRAINT PK_NotificationEmails PRIMARY KEY,
    UserId         int            NOT NULL,
    Period         char(7)        NULL,
    Status         varchar(10)    NOT NULL,
    TokenHash      binary(32)     NOT NULL CONSTRAINT UQ_NotificationEmails_TokenHash UNIQUE,
    ResultCount    int            NOT NULL,
    CreatedAt      datetime2      NOT NULL CONSTRAINT DF_NotificationEmails_CreatedAt DEFAULT SYSDATETIME(),
    SentAt         datetime2      NULL,
    Error          nvarchar(1000) NULL,
    CONSTRAINT FK_NotificationEmails_Users FOREIGN KEY (UserId)
        REFERENCES auth.Users (UserId) ON DELETE CASCADE
);
GO

CREATE INDEX IX_NotificationEmails_UserId_Period ON auth.NotificationEmails (UserId, Period);
GO

CREATE TABLE auth.NotificationEmailResults (
    NotificationId int NOT NULL,
    OceanSwimsId   int NOT NULL,
    CONSTRAINT PK_NotificationEmailResults PRIMARY KEY (NotificationId, OceanSwimsId),
    CONSTRAINT FK_NotificationEmailResults_Email FOREIGN KEY (NotificationId)
        REFERENCES auth.NotificationEmails (NotificationId) ON DELETE CASCADE
);
GO
