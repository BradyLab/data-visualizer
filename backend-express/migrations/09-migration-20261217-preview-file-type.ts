// Migration 09: adds the PREVIEW file type (the optional image shown in place of the plots until they are generated)
// to the Postgres enum behind Files.type. up() applies the change; down() cannot remove an enum value, so it only removes the preview files' rows
"use strict";

import { QueryTypes, type QueryInterface, type Sequelize } from "sequelize";

// Minimal logger so migration errors/info are easy to spot in console output
const migrationLogger = {
    error: (e: unknown) => {
        console.error("[Migrations]", e);
    },
    info: (...args: unknown[]) => {
        console.log("[Migrations]", ...args);
    },
};

// Apply the migration; IF NOT EXISTS because a database created from migration 04 after this type was added already has the value
export async function up(queryInterface: QueryInterface, sequelize: Sequelize) {
    try {
        await queryInterface.sequelize.query(`ALTER TYPE "enum_Files_type" ADD VALUE IF NOT EXISTS 'PREVIEW'`);
    } catch (error) {
        migrationLogger.error(error);
        throw error;
    }
}

// Revert the migration: Postgres cannot drop a single enum value, so the value stays and only the rows that use it are deleted
// (their files on disk are left in <UPLOAD_DIR>/preview)
export async function down(queryInterface: QueryInterface, sequelize: Sequelize) {
    try {
        await queryInterface.sequelize.query(`DELETE FROM "Files" WHERE "type" = 'PREVIEW'`, { type: QueryTypes.DELETE });
    } catch (error) {
        migrationLogger.error(error);
        throw error;
    }
}

// Export both functions as the default export for the migration runner
export default { up, down };
