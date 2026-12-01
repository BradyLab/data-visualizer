// Creates the first administrator of a production database (see src/services/adminBootstrap.ts). Run on the server, inside the backend container:
//   docker compose -f docker-compose.prod.yml exec -e ADMIN_EMAIL=you@example.org -e ADMIN_NAME="Your Name" backend npm run admin:create
// Prints a temporary password once; it is not stored anywhere readable, so copy it from the terminal. Safe to run again: nothing happens if
// the user already exists.
import "dotenv/config";
import "reflect-metadata";
import { sequelize } from "@src/database.ts";
import { createFirstAdmin } from "@src/services/adminBootstrap.ts";

try {
    const result = await createFirstAdmin();
    if (result.created) {
        console.log(`Created the administrator ${result.email}.`);
        console.log(`Temporary password (shown only now): ${result.password}`);
        console.log("Log in with it; the app then asks for a new password.");
    } else {
        console.log(`${result.email} already exists; nothing was changed.`);
    }
} catch (err) {
    console.error(err instanceof Error ? err.message : err);
    process.exitCode = 1;
} finally {
    await sequelize.close();
}
