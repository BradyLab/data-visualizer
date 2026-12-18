// Unit tests for the emails: skipped without config, never throw, and hand the right message and SMTP settings to nodemailer (which is mocked)
import { test, beforeEach, afterEach, mock } from "node:test";
import assert from "node:assert/strict";
import nodemailer from "nodemailer";
import { isNoticeConfigured, sendInviteEmail, sendNotice } from "@src/services/email.ts";

const invite = { name: "New User", email: "new@example.com", invitedBy: { name: "Ada Admin", email: "ada@example.com" } };
const SETTINGS = ["SMTP_HOST", "SMTP_PORT", "SMTP_SECURE", "SMTP_USER", "SMTP_PASS", "SMTP_FROM", "NOTIFY_EMAIL_TO"] as const;
const realNodeEnv = process.env.NODE_ENV;

interface Sent {
    options: any;
    message: { from: string; to: string; cc?: string; subject: string; text: string };
}

/** Replaces the SMTP connection; every message is recorded, and fails(message) can make a send throw */
const mockSmtp = (fails: (message: Sent["message"]) => boolean = () => false) => {
    const sent: Sent[] = [];
    mock.method(nodemailer, "createTransport", (options: any) => ({
        sendMail: async (message: Sent["message"]) => {
            if (fails(message)) throw new Error("server refused");
            sent.push({ options, message });
        },
        close: () => {},
    }));
    return sent;
};

// `npm test` runs with NODE_ENV=test, which disables sending; these tests turn it back on but only ever against a mocked transport
beforeEach(() => {
    process.env.NODE_ENV = "development";
    delete process.env.EMAIL_DISABLED;
    process.env.FRONTEND_URL = "https://viz.example.com";
    for (const key of SETTINGS) delete process.env[key];
    process.env.SMTP_HOST = "smtp.example.org";
    process.env.SMTP_FROM = "Viz <viz@example.org>";
});

afterEach(() => {
    mock.restoreAll();
    process.env.NODE_ENV = realNodeEnv;
    delete process.env.EMAIL_DISABLED;
});

test("sendInviteEmail sends nothing under NODE_ENV=test or EMAIL_DISABLED, even when fully configured", async () => {
    const sent = mockSmtp();
    process.env.NODE_ENV = "test";
    assert.equal(await sendInviteEmail(invite), false);
    process.env.NODE_ENV = "development";
    process.env.EMAIL_DISABLED = "true";
    assert.equal(await sendInviteEmail(invite), false);
    assert.equal(sent.length, 0);
});

test("sendInviteEmail does nothing and returns false when SMTP is not configured", async () => {
    delete process.env.SMTP_FROM;
    const sent = mockSmtp();
    assert.equal(await sendInviteEmail(invite), false);
    assert.equal(sent.length, 0);
});

test("sendInviteEmail names the admin and the login page, with no password in it", async () => {
    const sent = mockSmtp();
    assert.equal(await sendInviteEmail(invite), true);
    assert.equal(sent.length, 1);
    const { message } = sent[0]!;
    assert.equal(message.to, "new@example.com");
    assert.equal(message.from, "Viz <viz@example.org>");
    assert.equal(message.cc, "ada@example.com"); // the inviting admin is copied
    assert.match(message.text, /reach out to Ada Admin at ada@example\.com/);
    assert.match(message.text, /https:\/\/viz\.example\.com/);
});

test("the SMTP settings reach nodemailer: STARTTLS is required and implicit TLS is used only with SMTP_SECURE=true, login only when both user and password are set", async () => {
    let sent = mockSmtp();
    await sendInviteEmail(invite);
    assert.deepEqual(
        {
            host: sent[0]!.options.host,
            port: sent[0]!.options.port,
            secure: sent[0]!.options.secure,
            auth: sent[0]!.options.auth,
        },
        { host: "smtp.example.org", port: 587, secure: false, auth: undefined }
    );
    mock.restoreAll();
    assert.equal(sent[0]!.options.requireTLS, true);
    mock.restoreAll();
    Object.assign(process.env, { SMTP_PORT: "465", SMTP_SECURE: "true", SMTP_USER: "u", SMTP_PASS: "p" });
    sent = mockSmtp();
    await sendInviteEmail(invite);
    assert.equal(sent[0]!.options.port, 465);
    assert.equal(sent[0]!.options.secure, true);
    assert.deepEqual(sent[0]!.options.auth, { user: "u", pass: "p" });
    mock.restoreAll();
    process.env.SMTP_SECURE = "false"; // false means STARTTLS, not implicit TLS
    sent = mockSmtp();
    await sendInviteEmail(invite);
    assert.equal(sent[0]!.options.secure, false);
});

test("sendInviteEmail returns false, without throwing, when the server refuses", async () => {
    mockSmtp(() => true);
    assert.equal(await sendInviteEmail(invite), false);
});

// ---- notices to the lab (NOTIFY_EMAIL_TO) ----

const configureNotices = () => {
    process.env.NOTIFY_EMAIL_TO = "lab@example.org , boss@example.org,";
};

test("sendNotice does nothing unless SMTP and a recipient are configured, or under NODE_ENV=test", async () => {
    const sent = mockSmtp();
    assert.equal(isNoticeConfigured(), false); // no recipient
    assert.equal(await sendNotice("s", "m"), false);
    configureNotices();
    process.env.NODE_ENV = "test";
    assert.equal(await sendNotice("s", "m"), false);
    process.env.NODE_ENV = "development";
    delete process.env.SMTP_HOST;
    assert.equal(await sendNotice("s", "m"), false);
    assert.equal(sent.length, 0);
});

test("sendNotice sends one message per recipient, with the subject and text as given", async () => {
    configureNotices();
    const sent = mockSmtp();
    assert.equal(isNoticeConfigured(), true);
    assert.equal(await sendNotice("Subject", "Body text"), true);
    assert.deepEqual(
        sent.map((s) => [s.message.to, s.message.subject, s.message.text]),
        [
            ["lab@example.org", "Subject", "Body text"],
            ["boss@example.org", "Subject", "Body text"],
        ]
    );
});

test("sendNotice returns false, without throwing, when a message fails, and still tries the other recipients", async () => {
    configureNotices();
    const sent = mockSmtp((m) => m.to === "lab@example.org");
    assert.equal(await sendNotice("s", "m"), false);
    assert.deepEqual(
        sent.map((s) => s.message.to),
        ["boss@example.org"]
    );
});
