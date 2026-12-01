// Tests for creating the first administrator (services/adminBootstrap); the database calls are stubbed
import { test, afterEach, mock } from "node:test";
import assert from "node:assert/strict";
import { UniqueConstraintError } from "sequelize";
import { UserRoles, UserStatus } from "@commons/user.ts";
import { Users } from "@src/models/user.ts";
import { adminInput, createFirstAdmin } from "@src/services/adminBootstrap.ts";
import { verifyPassword } from "@src/services/auth.ts";

afterEach(() => mock.restoreAll());

const env = { ADMIN_EMAIL: "  boss@example.org ", ADMIN_NAME: " The Boss " };

test("the email and name are required, trimmed, and the email must look like one", () => {
    assert.deepEqual(adminInput(env), { email: "boss@example.org", name: "The Boss" });
    assert.throws(() => adminInput({}), /ADMIN_EMAIL and ADMIN_NAME/);
    assert.throws(() => adminInput({ ADMIN_EMAIL: "boss@example.org" }), /ADMIN_EMAIL and ADMIN_NAME/);
    assert.throws(() => adminInput({ ADMIN_EMAIL: "  ", ADMIN_NAME: "x" }), /ADMIN_EMAIL and ADMIN_NAME/);
    assert.throws(() => adminInput({ ADMIN_EMAIL: "not-an-email", ADMIN_NAME: "x" }), /not an email address/);
});

test("creates an INVITED admin whose stored password is the hash of the one it returns", async () => {
    mock.method(Users, "findOne", async () => null);
    const create = mock.method(Users, "create", async (values: unknown) => values as Users);
    const result = await createFirstAdmin(env);
    assert.ok(result.created);
    assert.equal(result.email, "boss@example.org");
    assert.ok(result.password.length >= 16);
    const stored = create.mock.calls[0]?.arguments[0] as unknown as Users;
    assert.equal(stored.email, "boss@example.org");
    assert.equal(stored.name, "The Boss");
    assert.equal(stored.role, UserRoles.ADMIN);
    assert.equal(stored.status, UserStatus.INVITED);
    assert.notEqual(stored.password, result.password);
    assert.ok(await verifyPassword(result.password, stored.password));
});

test("each run makes a different password", async () => {
    mock.method(Users, "findOne", async () => null);
    mock.method(Users, "create", async (values: unknown) => values as Users);
    const a = await createFirstAdmin(env);
    const b = await createFirstAdmin(env);
    assert.ok(a.created && b.created);
    assert.notEqual(a.password, b.password);
});

test("an existing user with that email is left alone, whatever its role", async () => {
    mock.method(Users, "findOne", async () => ({ email: "boss@example.org", role: UserRoles.EXTERNAL }));
    const create = mock.method(Users, "create", async () => assert.fail("must not create"));
    assert.deepEqual(await createFirstAdmin(env), { created: false, email: "boss@example.org" });
    assert.equal(create.mock.callCount(), 0);
});

test("losing a race to another run counts as already existing; other errors are not hidden", async () => {
    mock.method(Users, "findOne", async () => null);
    mock.method(Users, "create", async () => {
        throw new UniqueConstraintError({});
    });
    assert.deepEqual(await createFirstAdmin(env), { created: false, email: "boss@example.org" });
    mock.restoreAll();
    mock.method(Users, "findOne", async () => null);
    mock.method(Users, "create", async () => {
        throw new Error("database down");
    });
    await assert.rejects(createFirstAdmin(env), /database down/);
});

test("without the settings nothing is looked up or created", async () => {
    const find = mock.method(Users, "findOne", async () => null);
    await assert.rejects(createFirstAdmin({}), /ADMIN_EMAIL/);
    assert.equal(find.mock.callCount(), 0);
});
