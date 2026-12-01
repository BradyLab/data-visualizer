// Creates the first administrator of a production database. The development seeders are not run in production (they hold real people's
// emails), so without this there would be no way to log in the first time. Used by scripts/create-admin.ts (npm run admin:create)
import { UniqueConstraintError } from "sequelize";
import { UserRoles, UserStatus } from "@commons/user.ts";
import { Users } from "@src/models/user.ts";
import { generatePassword, hashPassword } from "@src/utils/password.ts";

type Env = Record<string, string | undefined>;

/** What happened: the account that was created, with its one-time temporary password, or the account that was already there */
export type FirstAdminResult = { created: true; email: string; password: string } | { created: false; email: string };

// One "@", no spaces, a dot in the domain: only to catch typos, the real check is that the person can log in
const EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

/** Reads ADMIN_EMAIL and ADMIN_NAME; throws an Error whose message says what is missing or wrong */
export const adminInput = (env: Env = process.env) => {
    const email = env.ADMIN_EMAIL?.trim();
    const name = env.ADMIN_NAME?.trim();
    if (!email || !name) throw new Error("Set ADMIN_EMAIL and ADMIN_NAME (the new administrator's email address and name)");
    if (!EMAIL_PATTERN.test(email)) throw new Error(`ADMIN_EMAIL "${email}" is not an email address`);
    return { email, name };
};

/**
 * Creates one ADMIN in the INVITED state with a random temporary password, which the person must change at their first login.
 * Does nothing (created: false) when a user with that email already exists, so running it again is harmless and never resets a password.
 */
export const createFirstAdmin = async (env: Env = process.env): Promise<FirstAdminResult> => {
    const { email, name } = adminInput(env);
    if (await Users.findOne({ where: { email } })) return { created: false, email };
    const password = generatePassword();
    try {
        await Users.create({
            email,
            name,
            password: await hashPassword(password),
            role: UserRoles.ADMIN,
            status: UserStatus.INVITED,
        } as Users);
    } catch (err) {
        // Two runs at the same moment: the other one won
        if (err instanceof UniqueConstraintError) return { created: false, email };
        throw err;
    }
    return { created: true, email, password };
};
