// Shared file types used by both the frontend and backend
import type { Timestamp } from "./general.ts";

// Kinds of file attached to a dataset (at most one per kind per version per dataset, and at most one current version per kind)
export enum FileTypes {
    COVER = "COVER",
    RDS = "RDS",
    TISSUE_PLOT = "TISSUE_PLOT",
    // Optional image shown in place of the plots until they are generated (same rules as the cover)
    PREVIEW = "PREVIEW",
}

// The file types that are images shown on the dataset pages: readable by anyone who may view the dataset and served inline
export const IMAGE_TYPES: readonly FileTypes[] = [FileTypes.COVER, FileTypes.PREVIEW];
export const isImageType = (type: FileTypes) => IMAGE_TYPES.includes(type);

// A file record as stored in the Files table
export interface IFile {
    id: string;
    dataset_id: string;
    user_id: string;
    type: FileTypes;
    sizeBytes: number;
    ogName: string;
    version: number;
    updates: string | null;
    isCurrent: boolean;
    createdAt: Timestamp;
    updatedAt: Timestamp | null;
}
