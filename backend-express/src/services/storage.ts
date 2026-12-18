// On-disk storage for uploaded files: RDS files go in <UPLOAD_DIR>/rds, cover photos in <UPLOAD_DIR>/cover, preview images in <UPLOAD_DIR>/preview and tissue maps in <UPLOAD_DIR>/tissue
// Each stored file is named <dataset_id>_<type>_v<version><extension> (extension lowercased from the original name), so its path can always be rebuilt from its record
// Only the current version of a file is kept on disk; older versions stay in the Files table without a file
import { mkdir, rename, rm, stat } from "node:fs/promises";
import path from "node:path";
import { FileTypes } from "@commons/file.ts";

// Root upload folder; /data/uploads unless UPLOAD_DIR is set
export const UPLOAD_DIR = process.env.UPLOAD_DIR || "/data/uploads";

// Derived plot data: one folder per dataset, <PARQUET_DIR>/<dataset_id>/ (read by the Shiny app, written by the preprocessing job).
// A sibling of the upload folder (/data/parquet) unless PARQUET_DIR is set
export const PARQUET_DIR = process.env.PARQUET_DIR || path.join(path.dirname(UPLOAD_DIR), "parquet");

// Folder for each file type
const TYPE_DIRS: Record<FileTypes, string> = {
    [FileTypes.RDS]: path.join(UPLOAD_DIR, "rds"),
    [FileTypes.COVER]: path.join(UPLOAD_DIR, "cover"),
    [FileTypes.TISSUE_PLOT]: path.join(UPLOAD_DIR, "tissue"),
    [FileTypes.PREVIEW]: path.join(UPLOAD_DIR, "preview"),
};

// Incoming uploads land here first (same filesystem as the final folders, so the move is a cheap rename) until they are validated
export const TMP_DIR = path.join(UPLOAD_DIR, "tmp");

// Extensions accepted for each file type
export const ALLOWED_EXTENSIONS: Record<FileTypes, string[]> = {
    [FileTypes.RDS]: [".rds"],
    [FileTypes.COVER]: [".jpg", ".jpeg", ".png", ".webp", ".gif"],
    [FileTypes.TISSUE_PLOT]: [".csv"],
    [FileTypes.PREVIEW]: [".jpg", ".jpeg", ".png", ".webp", ".gif"],
};

// Largest accepted cover photo, preview image and tissue map; RDS files are only bound by MAX_UPLOAD_BYTES in services/tus.ts
export const MAX_IMAGE_BYTES = 25 * 1024 * 1024;
export const MAX_TISSUE_PLOT_BYTES = 50 * 1024 * 1024;
// The size limit of each file type that has one
export const MAX_BYTES: Partial<Record<FileTypes, number>> = {
    [FileTypes.COVER]: MAX_IMAGE_BYTES,
    [FileTypes.PREVIEW]: MAX_IMAGE_BYTES,
    [FileTypes.TISSUE_PLOT]: MAX_TISSUE_PLOT_BYTES,
};

/** Lowercased extension of an uploaded file name (including the dot), or "" */
export const extensionOf = (ogName: string) => path.extname(ogName).toLowerCase();

/** Creates the upload, temporary and Parquet folders if they do not exist yet */
export const ensureDirs = async () => {
    await Promise.all([TMP_DIR, PARQUET_DIR, ...Object.values(TYPE_DIRS)].map((dir) => mkdir(dir, { recursive: true })));
};

// The parts of a file record that decide where it is stored
type StoredFile = { dataset_id: string; type: FileTypes; version: number; ogName: string };

/** Where this file is (or will be) stored */
export const storedPath = (file: StoredFile) =>
    path.join(TYPE_DIRS[file.type], `${file.dataset_id}_${file.type}_v${file.version}${extensionOf(file.ogName)}`);

/** Moves a validated upload from its temporary location to its final place */
export const store = async (tmpPath: string, file: StoredFile) => {
    await rename(tmpPath, storedPath(file));
};

/** Deletes files from disk, ignoring ones that are already gone */
export const removeStored = async (files: StoredFile[]) => {
    await Promise.all(files.map((file) => rm(storedPath(file), { force: true })));
};

/** Folder holding a dataset's Parquet files (the id comes from the database, never from a client-chosen name) */
export const parquetPath = (datasetId: string) => path.join(PARQUET_DIR, datasetId);

/** True if the dataset's folder holds its cells table, i.e. the preprocessing job published its output */
export const hasParquet = (datasetId: string) =>
    stat(path.join(parquetPath(datasetId), "cells.parquet")).then(
        (s) => s.isFile(),
        () => false
    );

/** Deletes a dataset's Parquet folder, and the half-built (.tmp) and replaced (.old) ones the preprocessing job can leave next to it */
export const removeParquet = async (datasetId: string) => {
    await Promise.all([
        rm(parquetPath(datasetId), { recursive: true, force: true }),
        rm(`${parquetPath(datasetId)}.tmp`, { recursive: true, force: true }),
        rm(`${parquetPath(datasetId)}.old`, { recursive: true, force: true }),
    ]);
};

/** Deletes only the half-built folder a failed preprocessing run leaves next to the dataset's Parquet folder, never the published data */
export const removeParquetTmp = (datasetId: string) => rm(`${parquetPath(datasetId)}.tmp`, { recursive: true, force: true });

/**
 * The files the preprocessing job writes into a dataset's Parquet folder (see shiny/README.md). The large-memory worker may upload only
 * these names. The first four are always written; scale_data.parquet only when the object has scale.data. Add a new file here when
 * preprocess.R starts writing one
 */
export const PARQUET_FILES = [
    "cells.parquet",
    "genes.parquet",
    "expression.parquet",
    "column_levels.parquet",
    "scale_data.parquet",
] as const;
export const REQUIRED_PARQUET_FILES: readonly string[] = PARQUET_FILES.slice(0, 4);

/** Where a dataset's Parquet folder is built before it is published (the same place preprocess.R builds it) */
export const parquetTmpPath = (datasetId: string) => `${parquetPath(datasetId)}.tmp`;

/** Size of a file in bytes, or null if it does not exist */
export const sizeOf = (file: string) =>
    stat(file).then(
        (s) => (s.isFile() ? s.size : null),
        () => null
    );

/**
 * Replaces the dataset's published Parquet folder with the finished one built next to it, as preprocess.R does at its end: the old folder
 * is moved aside first, so the viewer is without data only for an instant, and removed once the new one is in place
 */
export const publishParquet = async (datasetId: string) => {
    const final = parquetPath(datasetId);
    const old = `${final}.old`;
    await rm(old, { recursive: true, force: true });
    const hadOld = await stat(final).then(
        () => true,
        () => false
    );
    if (hadOld) await rename(final, old);
    await rename(parquetTmpPath(datasetId), final);
    await rm(old, { recursive: true, force: true });
};
