// Pinia store for dataset files: cached images (cover, preview), the upload in progress, and data file downloads (wraps the file API calls)
import { reactive, ref } from "vue";
import { defineStore } from "pinia";
import { FileTypes, isImageType } from "@commons/file";
import { fileApi } from "@src/api/file";
import { useSocketStore } from "@src/stores/socket";
import { SocketEvent } from "@commons/socket";

// What the progress bar says for each kind of file
const UPLOAD_LABELS: Record<FileTypes, string> = {
    [FileTypes.COVER]: "Uploading cover photo",
    [FileTypes.RDS]: "Uploading .rds file",
    [FileTypes.TISSUE_PLOT]: "Uploading tissue map",
    [FileTypes.PREVIEW]: "Uploading preview image",
};

// Cache key of one dataset's image of one type
const imageKey = (datasetId: string, type: FileTypes) => `${type}:${datasetId}`;
const splitKey = (key: string) => {
    const i = key.indexOf(":");
    return [key.slice(0, i) as FileTypes, key.slice(i + 1)] as const;
};

export const useFileStore = defineStore("file", () => {
    // Image object URL per dataset and type (see imageKey); null means the dataset has no such image, a missing key means not loaded yet
    const images = ref<Record<string, string | null>>({});
    // Image requests in flight, so several components asking for the same image share one request
    const pendingImages = new Map<string, Promise<void>>();
    // Bumped by clear() so an image that finishes loading for the previous viewer is thrown away
    let generation = 0;

    // The file being uploaded: its label and how much has been sent (0 to 1); null when nothing is uploading
    const uploading = ref<{ label: string; fraction: number } | null>(null);
    // True while a data file download is being started
    const downloading = ref(false);

    /** The cached image URL of a dataset (undefined until loaded, null if it has none); reactive, so components can compute from it */
    const imageUrl = (datasetId: string, type: FileTypes) => images.value[imageKey(datasetId, type)];

    // Frees a cached image (the browser keeps the image data in memory until its object URL is revoked) and forgets it, so it is loaded again on demand.
    // A request still in flight is forgotten too: its answer predates whatever made the image stale (e.g. a new upload), so it must not be stored.
    // Nothing else would ask again, since an entry that was never loaded does not change when deleted, so the image is requested anew here
    function dropImage(datasetId: string, type: FileTypes) {
        const key = imageKey(datasetId, type);
        const url = images.value[key];
        if (url) URL.revokeObjectURL(url);
        delete images.value[key];
        if (pendingImages.delete(key)) loadImage(datasetId, type).catch(() => {});
    }

    /** Loads a dataset's image (cover by default) into `images` unless it is already loaded or loading; rejects if the request fails (nothing is cached then, so a later call retries) */
    function loadImage(datasetId: string, type: FileTypes = FileTypes.COVER) {
        const key = imageKey(datasetId, type);
        if (key in images.value) return Promise.resolve();
        const existing = pendingImages.get(key);
        if (existing) return existing;
        const started = generation;
        const request = fileApi
            .getImage(datasetId, type)
            .then((blob) => {
                // Dropped (see dropImage) or cleared while in flight: the answer is out of date
                if (started === generation && pendingImages.get(key) === request)
                    images.value[key] = blob ? URL.createObjectURL(blob) : null;
            })
            // Only forget this request: after clear(), the entry may belong to a newer request for the same image
            .finally(() => {
                if (pendingImages.get(key) === request) pendingImages.delete(key);
            });
        pendingImages.set(key, request);
        return request;
    }

    /**
     * Uploads a file to a dataset and tracks its progress in `uploading`. A new image replaces the cached one (shown by DatasetImage
     * as soon as it reloads). The backend assigns the version number; updates (notes on what changed) is only accepted for RDS files
     */
    async function uploadFile(datasetId: string, type: FileTypes, file: File, updates?: string) {
        // Reactive, so updating its fraction below notifies whatever shows `uploading` (a plain object would be wrapped in a separate proxy)
        const progress = reactive({
            label: UPLOAD_LABELS[type],
            fraction: 0,
        });
        uploading.value = progress;
        try {
            await fileApi.uploadFile(datasetId, type, file, updates, (fraction) => (progress.fraction = fraction));
            if (isImageType(type)) dropImage(datasetId, type);
        } finally {
            // Only clear our own entry: if a newer upload has replaced it, that one is still running and owns `uploading`
            if (uploading.value === progress) uploading.value = null;
        }
    }

    /** Starts the browser's download of a dataset's current .rds file; rejects with a 404 axios error if there is none, 403 without download access */
    async function downloadRds(datasetId: string) {
        downloading.value = true;
        try {
            await fileApi.downloadRds(datasetId);
        } finally {
            downloading.value = false;
        }
    }

    /** Forgets every cached image (what a viewer may see depends on who they are, so call on login and logout) */
    function clear() {
        generation++;
        pendingImages.clear();
        for (const key of Object.keys(images.value)) {
            const [type, datasetId] = splitKey(key);
            dropImage(datasetId, type);
        }
    }

    // Another user uploaded a new image: drop the cached one, and DatasetImage loads the new one (it watches the cache).
    // Data files are not cached here, so there is nothing to refresh for them
    useSocketStore().on(SocketEvent.FILE_UPLOADED, ({ file }) => {
        if (isImageType(file.type)) dropImage(file.dataset_id, file.type);
    });

    // A file was deleted (on its own, or with its uploader): the cached image may be gone, so drop it and let DatasetImage ask again
    useSocketStore().on(SocketEvent.FILE_REMOVED, ({ dataset_id, type }) => {
        if (isImageType(type)) dropImage(dataset_id, type);
    });

    return { images, imageUrl, uploading, downloading, loadImage, uploadFile, downloadRds, clear };
});
