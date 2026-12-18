<script setup lang="ts">
// One of a dataset's images (its cover by default, or its preview), cached in the file store (so it is fetched with the login header and
// images of private datasets work). Datasets without the image, or whose image fails to load, show a block in the theme's primary color of
// `height` instead, or nothing when no height is given. `alt` describes the image (empty, i.e. decorative, by default)
import { computed, watch } from "vue";
import { FileTypes } from "@commons/file";
import { useFileStore } from "@src/stores/file";

const props = withDefaults(defineProps<{ datasetId: string; height?: number; type?: FileTypes; alt?: string }>(), {
    type: FileTypes.COVER,
});
const fileStore = useFileStore();

// undefined until loaded, null when the dataset has no such image
const src = computed(() => fileStore.imageUrl(props.datasetId, props.type));

// Asks for the image when the dataset changes, and again when the cached one was dropped (a new upload, or a login change)
// A failed request is ignored: the fallback block stays
watch(
    [() => props.datasetId, () => props.type, src],
    () => {
        if (src.value === undefined) fileStore.loadImage(props.datasetId, props.type).catch(() => {});
    },
    { immediate: true }
);
</script>

<template>
    <!-- Loaded image shown whole at its own aspect ratio (no fixed height), or the fallback color block of `height` -->
    <v-img v-if="src" :src="src" :alt="alt ?? ''"></v-img>
    <div v-else-if="height" class="image-fallback" aria-hidden="true" :style="{ height: `${height}px` }"></div>
</template>

<style scoped>
/* Shown while the image loads and for datasets without one */
.image-fallback {
    background-color: rgb(var(--v-theme-primary));
}
</style>
