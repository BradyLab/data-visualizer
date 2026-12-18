// Request handlers for Files; thin wrappers that call the file service and shape the HTTP response
import { Request, Response } from "express";
import * as service from "@src/services/file.ts";
import { IFile } from "@src/models/file.ts";
import { diff, logActivity, toPlain } from "@src/services/activity.ts";
import { authorizeDataset, caller, hasAccess, type Access } from "@src/services/access.ts";
import { pick } from "@src/utils/pick.ts";
import { PermissionOptions } from "@commons/permissions.ts";
import { UserRoles, UserStatus } from "@commons/user.ts";
import { Users } from "@src/models/user.ts";
import { ActivityType } from "@commons/activity.ts";
import { FileTypes, isImageType } from "@commons/file.ts";
import * as storage from "@src/services/storage.ts";
import * as processing from "@src/services/processing.ts";
import { emitFileRemoved } from "@src/services/socket.ts";
import { signDownloadToken, verifyDownloadToken } from "@src/services/auth.ts";

// Once uploaded, only the update notes can change (the stored file and its version are fixed; upload a new version instead)
const FILE_UPDATE_FIELDS = ["updates"] as const;

// What a viewer needs on the dataset to read a file, its bytes or its record: images (cover, preview) are shown to anyone who can see
// the dataset, data files (RDS, tissue map) need DOWNLOAD, so someone who may only view the plots does not learn what was uploaded
const readAccess = (type: FileTypes) => (isImageType(type) ? PermissionOptions.VIEW : PermissionOptions.DOWNLOAD);

// Files follow the access rules of their dataset: VIEW (covers) or DOWNLOAD (data files) to read, EDIT to upload (see services/tus.ts), change or delete.
// Loads a file and checks the caller's access to its dataset (`min` can depend on the file); on failure it sends 404/403 and returns null
const authorizeFile = async (res: Response, id: string, min: PermissionOptions | ((file: IFile) => PermissionOptions)) => {
    const file = await service.getById(id);
    if (!file) {
        console.log("[FILE CONTROLLER] File not found");
        res.status(404).json({ error: "File not found" });
        return null;
    }
    return (await authorizeDataset(res, file.dataset_id, typeof min === "function" ? min(file) : min, "File not found"))
        ? file
        : null;
};

// The files of a dataset that someone with this access may know about: all of them from DOWNLOAD up, otherwise only the cover
const readableFiles = async (datasetId: string, access: Access) =>
    (await service.getAll(datasetId)).filter((file) => hasAccess(access, readAccess(file.type)));

// GET /files?dataset_id=... lists the files of one dataset the caller may view (only the cover unless they may download);
// without dataset_id only admins may list every file
export const list = async (req: Request, res: Response) => {
    console.log("[FILE CONTROLLER] Attempting to list files...");
    const datasetId = typeof req.query.dataset_id === "string" ? req.query.dataset_id : undefined;
    if (datasetId) {
        const authorized = await authorizeDataset(res, datasetId, PermissionOptions.VIEW);
        if (!authorized) return;
        return res.status(200).json(await readableFiles(datasetId, authorized.access));
    }
    if (caller(res)?.role !== UserRoles.ADMIN) {
        return res.status(caller(res) ? 403 : 401).json({ error: caller(res) ? "Forbidden" : "Unauthorized" });
    }
    res.status(200).json(await service.getAll());
};

/**
 * GET /byDataset/:datasetId : lists the files of one dataset (200), only the cover unless the caller may download;
 * 404 if it does not exist or the caller cannot view it
 */
export const listByDataset = async (req: Request, res: Response) => {
    console.log("[FILE CONTROLLER] Attempting to list files by dataset...");
    const authorized = await authorizeDataset(res, req.params.datasetId as string, PermissionOptions.VIEW);
    if (!authorized) return;
    res.status(200).json(await readableFiles(req.params.datasetId as string, authorized.access));
};

/**
 * GET /:id : returns one file (200). 404 if it does not exist or its dataset is not visible to the caller,
 * 403 for a data file when the caller may view the dataset but not download from it
 */
export const get = async (req: Request, res: Response) => {
    console.log("[FILE CONTROLLER] Attempting to get file...");
    const item = await authorizeFile(res, req.params.id as string, (file) => readAccess(file.type));
    if (item) res.status(200).json(item);
};

/** PUT /:id : updates an existing file (200); needs EDIT access to its dataset (404 if not found or not visible, 403 otherwise) */
export const update = async (req: Request, res: Response) => {
    console.log("[FILE CONTROLLER] Attempting to update file...");
    const file = await authorizeFile(res, req.params.id as string, PermissionOptions.EDIT);
    if (!file) return;
    const fields = pick<IFile>(req.body, FILE_UPDATE_FIELDS);
    const invalid = service.validateFileFields(fields);
    if (invalid) return res.status(400).json({ error: invalid });
    // Update notes are only collected for RDS files
    if (fields.updates && file.type !== FileTypes.RDS)
        return res.status(400).json({ error: "updates are only allowed on RDS files" });
    const updated = await service.update(file.id, fields);
    // There is no FILE_UPDATED type, so a changed file record (only its update notes can change) is logged as FILE_UPLOADED
    const changes = updated && diff(file, updated, FILE_UPDATE_FIELDS);
    if (changes) await logActivity(res, ActivityType.FILE_UPLOADED, { file_id: file.id, dataset_id: file.dataset_id, changes });
    res.status(200).json(updated);
};

/** DELETE /:id : deletes a file (204 with no body); needs EDIT access to its dataset (404 if not found or not visible, 403 otherwise) */
export const remove = async (req: Request, res: Response) => {
    console.log("[FILE CONTROLLER] Attempting to delete file...");
    const file = await authorizeFile(res, req.params.id as string, PermissionOptions.EDIT);
    if (!file) return;
    await service.remove(file.id);
    await storage.removeStored([file]);
    // The plot data was built from the current RDS, so without it the viewer must close and the Parquet must go
    if (file.type === FileTypes.RDS && file.isCurrent) await processing.reset(file.dataset_id);
    await logActivity(res, ActivityType.FILE_DELETED, toPlain(file));
    await emitFileRemoved(file);
    res.status(204).send();
};

// A file type from a route param, or null if it is not one
const parseType = (value: unknown) => {
    const type = String(value).toUpperCase();
    return (Object.values(FileTypes) as string[]).includes(type) ? (type as FileTypes) : null;
};

/**
 * GET /current/:datasetId/:type/content : sends the current file of that type (images inline, other files as a download), with Range support.
 * Needs VIEW access to the dataset for images (cover, preview) and DOWNLOAD for data files (404 if there is no such file or the dataset is not visible, 403 otherwise),
 * or a valid ?token= from the download-token route below, which is how a browser download (no Authorization header) proves access; the token acts as
 * the user it was issued to, whose account and access are re-checked on every use
 */
export const content = async (req: Request, res: Response) => {
    console.log("[FILE CONTROLLER] Attempting to send file...");
    const datasetId = req.params.datasetId as string;
    const type = parseType(req.params.type);
    if (!type) return res.status(400).json({ error: `type must be one of: ${Object.values(FileTypes).join(", ")}` });
    const token = typeof req.query.token === "string" ? req.query.token : null;
    const tokenInfo = token ? verifyDownloadToken(token) : null;
    if (token && !tokenInfo) return res.status(401).json({ error: "The download link has expired" });
    if (tokenInfo) {
        // Act as the user the link was issued to, as they are now: deleted, deactivated or still-invited users no longer get in
        const tokenUser = await Users.findByPk(tokenInfo.user, { attributes: { exclude: ["password"] } });
        if (!tokenUser || tokenUser.status !== UserStatus.ACTIVE)
            return res.status(401).json({ error: "The download link is no longer valid" });
        res.locals.user = tokenUser;
    }
    // Same check with or without a token, so access revoked since the link was issued also ends the link
    if (!(await authorizeDataset(res, datasetId, readAccess(type)))) return;
    const file = await service.getCurrent(datasetId, type);
    // A token only opens the file it was issued for (if a newer version has replaced it since, the link no longer works)
    if (!file || (tokenInfo && tokenInfo.file !== file.id)) return res.status(404).json({ error: "File not found" });
    // Images are shown inline; everything else is sent as an attachment named after the original upload
    const send =
        isImageType(type)
            ? res.sendFile.bind(res)
            : (p: string, o: object, cb: (e?: Error) => void) => res.download(p, file.ogName, o, cb);
    send(storage.storedPath(file), { dotfiles: "allow", headers: { "Cache-Control": "private, no-cache" } }, (err?: Error) => {
        // The record exists but the file is gone from disk (or the client hung up, which needs no answer)
        if (err) {
            if (!res.headersSent) res.status(404).json({ error: "File not found" });
            return;
        }
        // Logged when the file is actually sent, not when a download token is issued. Images are not downloads, and a Range request
        // that doesn't start at the beginning is a resumed download that was already logged
        const range = req.headers.range;
        if (!isImageType(type) && (!range || /^bytes=0-/.test(range)))
            void logActivity(res, ActivityType.FILE_DOWNLOADED, {
                file_id: file.id,
                dataset_id: file.dataset_id,
                type: file.type,
                version: file.version,
            });
    });
};

/**
 * POST /current/:datasetId/:type/download-token : returns { token } for the current file of that type, valid for a few hours, to open
 * the content route in a browser download. Needs DOWNLOAD access to the dataset (404 if there is no such file or the dataset is not visible, 403 otherwise)
 */
export const downloadToken = async (req: Request, res: Response) => {
    console.log("[FILE CONTROLLER] Attempting to issue download token...");
    const type = parseType(req.params.type);
    if (!type) return res.status(400).json({ error: `type must be one of: ${Object.values(FileTypes).join(", ")}` });
    if (!(await authorizeDataset(res, req.params.datasetId as string, PermissionOptions.DOWNLOAD))) return;
    const file = await service.getCurrent(req.params.datasetId as string, type);
    if (!file) return res.status(404).json({ error: "File not found" });
    res.status(200).json({ token: signDownloadToken(file.id, res.locals.user.id) });
};
