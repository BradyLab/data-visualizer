// Sends the invite, password reset and lab notice emails through an SMTP server (nodemailer), configured with the SMTP_* settings in .env.
// The invite email never contains a password; the inviting admin passes that on separately. Kept behind these few functions so the provider can be swapped
import nodemailer from "nodemailer";

const SEND_TIMEOUT_MS = 10_000;

export interface InviteEmail {
    name: string;
    email: string;
    // The admin who sent the invite; named in the email text
    invitedBy: { name: string; email: string };
}

/** True when tests (NODE_ENV=test) or EMAIL_DISABLED=true ask for no real sending, whatever the SMTP settings in .env say */
const isEmailDisabled = () => process.env.NODE_ENV === "test" || process.env.EMAIL_DISABLED === "true";

/** True if the SMTP server and the sender address are set and sending is not disabled; otherwise invites are still created but no email goes out */
export const isEmailConfigured = () => !isEmailDisabled() && !!(process.env.SMTP_HOST && process.env.SMTP_FROM);

/** The addresses that get notices about the processing queue (NOTIFY_EMAIL_TO, comma separated; use a shared lab mailbox) */
const noticeRecipients = () =>
    (process.env.NOTIFY_EMAIL_TO ?? "")
        .split(",")
        .map((address) => address.trim())
        .filter(Boolean);

/** True if notices can be sent: the SMTP settings and at least one recipient */
export const isNoticeConfigured = () => isEmailConfigured() && noticeRecipients().length > 0;

/**
 * Sends one message, copied to `cc` if given. Port 465 uses implicit TLS; any other port starts plain and upgrades with STARTTLS when the server offers it
 * (override with SMTP_SECURE=true/false). SMTP_USER and SMTP_PASS are used for login when both are set. Throws if the server refuses.
 */
const send = async (to: string, subject: string, text: string, cc?: string) => {
    const port = Number(process.env.SMTP_PORT) || 587;
    const secure = process.env.SMTP_SECURE ? process.env.SMTP_SECURE === "true" : port === 465;
    const transport = nodemailer.createTransport({
        host: process.env.SMTP_HOST,
        port,
        secure,
        auth:
            process.env.SMTP_USER && process.env.SMTP_PASS
                ? { user: process.env.SMTP_USER, pass: process.env.SMTP_PASS }
                : undefined,
        connectionTimeout: SEND_TIMEOUT_MS,
        greetingTimeout: SEND_TIMEOUT_MS,
        socketTimeout: SEND_TIMEOUT_MS,
    });
    try {
        await transport.sendMail({ from: process.env.SMTP_FROM, to, cc, subject, text });
    } finally {
        transport.close();
    }
};

/**
 * Sends the invite email: who invited them and where to log in. Returns true if the server accepted it, false if email is not configured or
 * sending failed; it never throws, because the user already exists by the time it is called and a failed email must not fail the invite.
 */
export const sendInviteEmail = async ({ name, email, invitedBy }: InviteEmail) => {
    if (!isEmailConfigured()) {
        console.log("[EMAIL SERVICE] SMTP is not configured or is disabled, skipping the invite email");
        return false;
    }
    try {
        await send(
            email,
            `${name} - BradyVision Invitation`,
            `Welcome, ${name}!\n\n` +
                `You have received an invite to BradyVision, the Brady Lab's single cell data visualizer. Please visit ${process.env.FRONTEND_URL} to log in.` +
                `${invitedBy.name} will give you your temporary password separately. You will be asked to change it the first time you log in.` +
                `If you have any questions, please reach out to ${invitedBy.name} at ${invitedBy.email}.`,
            invitedBy.email // the inviting admin is copied, so they see it went out and can reply-all
        );
        console.log("[EMAIL SERVICE] Invite email sent successfully");
        return true;
    } catch (err) {
        console.error("[EMAIL SERVICE] Could not send the invite email", err);
        return false;
    }
};

export interface PasswordResetEmail {
    name: string;
    email: string;
    // The new temporary password; this is the one email that carries a password, so only ever send it to the account's own address
    password: string;
}

/**
 * Emails a user their new temporary password. Returns true if the server accepted it, false if email is not configured or sending
 * failed; never throws.
 */
export const sendPasswordResetEmail = async ({ name, email, password }: PasswordResetEmail) => {
    if (!isEmailConfigured()) {
        console.log("[EMAIL SERVICE] SMTP is not configured or email is disabled, skipping the reset email");
        return false;
    }
    try {
        await send(
            email,
            `BradyVision Password Reset - ${name}`,
            `Hello ${name},\n\n` +
                `You are recieving this email because a password reset was requested for the account associated with ${email}.` + 
                `Please use the password below next time you log into BradyVision at ${process.env.FRONTEND_URL}.` +
                `NEW PASSWORD: ${password}`
        );
        console.log("[EMAIL SERVICE] Password reset email sent successfully");
        return true;
    } catch (err) {
        // Only the error's name is logged: its message could echo the email, which holds the password
        console.error("[EMAIL SERVICE] Could not send the password reset email", (err as Error).name);
        return false;
    }
};

/**
 * Emails a short notice to the lab (for example "a dataset is waiting for the large-memory worker"), one message per recipient in
 * NOTIFY_EMAIL_TO. Returns true if every message was accepted; false if notices are not configured or any send failed. Never throws:
 * the notice is a courtesy and must not affect what it is about.
 */
export const sendNotice = async (subject: string, message: string) => {
    if (!isNoticeConfigured()) {
        console.log("[EMAIL SERVICE] Notices are not configured or are disabled, skipping the notice:", subject);
        return false;
    }
    let allSent = true;
    for (const to of noticeRecipients()) {
        try {
            await send(to, subject, message);
        } catch (err) {
            console.error("[EMAIL SERVICE] Could not send the notice", err);
            allSent = false;
        }
    }
    return allSent;
};
