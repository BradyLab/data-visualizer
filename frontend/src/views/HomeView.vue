<script setup lang="ts">
// Home page view: lists all datasets as clickable cards
import { onMounted, ref } from "vue";
import { useRouter } from "vue-router";
import DatasetCover from "@src/components/DatasetCover.vue";
import MarkdownContent from "@src/components/MarkdownContent.vue";
import { useAuthStore } from "@src/stores/auth";
import { useDatasetStore } from "@src/stores/dataset";
import { DatasetVisibility } from "@commons/dataset";

// Router instance used for programmatic navigation
const router = useRouter();

// Auth store, used to show the New Dataset button (and by the commented-out welcome message in the template)
const auth = useAuthStore();

// Dataset store, loaded when the page opens so new or edited datasets show up
const datasetStore = useDatasetStore();
// True once the list has loaded, so the "no datasets" banner doesn't flash while loading or appear when the load failed
const loaded = ref(false);
onMounted(() => {
    // If the request fails the grid is simply empty (the layout shows a warning, see datasetStore.loadFailed)
    datasetStore
        .fetchDatasets()
        .then(() => (loaded.value = true))
        .catch(() => {});
});

// Navigate to the given route path
function navTo(route: string) {
    router.push(route);
}
</script>

<template>
    <!-- Landing page: grid of dataset cards -->
    <v-container class="py-6">
        <!-- Welcome {{ auth.user.name }} -->
        <v-row class="align-center mt-5">
            <h1 class="text-h6 font-weight-bold my-0">BRADY LAB DATASETS</h1>
            <v-spacer />
            <v-btn v-if="auth.canCreateDatasets" class="align-center" @click="navTo('/dataset/new')">
                <template #prepend><v-icon>mdi-plus</v-icon></template>
                New Dataset
            </v-btn>
        </v-row>

        <v-alert v-if="loaded && !datasetStore.datasets.length" type="info" variant="tonal" class="mt-4">
            You don't have access to any datasets.
        </v-alert>

        <v-row>
            <!-- One card per dataset, linking to the dataset page -->
            <!-- The url slug is the unique key and the route param -->
            <!-- One card per row on phones, two from the sm breakpoint up -->
            <v-col cols="12" sm="6" class="d-flex" v-for="dataset in datasetStore.datasets" :key="dataset.url">
                <!-- :to makes the card a real link, so it can be tabbed to and opened in a new tab -->
                <v-card class="flex-grow-1 d-flex flex-column" :to="'/dataset/' + dataset.url">
                    <!-- Cover image, or a color block when the dataset has none -->
                    <DatasetCover :dataset-id="dataset.id" :height="110" />
                    <v-card-item>
                        <v-card-title tag="h2" class="text-body-2 font-weight-bold">{{ dataset.name }}</v-card-title>
                        <v-card-subtitle>
                            <div>Author: {{ dataset.ownerName ?? dataset.owner }}</div>
                            <div v-if="dataset.visibility === DatasetVisibility.PUBLIC">
                                Attribution: {{ dataset.attribution }}
                            </div>
                        </v-card-subtitle>
                        <!-- Description clamped to three lines -->
                        <v-card-text v-if="dataset.description" class="px-0 py-2">
                            <div
                                style="
                                    display: -webkit-box;
                                    -webkit-line-clamp: 3;
                                    line-clamp: 3;
                                    -webkit-box-orient: vertical;
                                    overflow: hidden;
                                "
                            >
                                <MarkdownContent :source="dataset.description" description no-links class="card-description" />
                            </div>
                        </v-card-text>
                    </v-card-item>
                </v-card>
            </v-col>
        </v-row>
    </v-container>
</template>

<style scoped>
/* The three-line clamp counts lines, so paragraphs and list items in a card description run together instead of stacking */
.card-description :deep(p) {
    display: inline;
    margin: 0;
}
.card-description :deep(ul),
.card-description :deep(ol) {
    display: inline;
    padding: 0;
    list-style: none;
}
.card-description :deep(li) {
    display: inline;
}
.card-description :deep(li)::before {
    content: "• ";
}
.card-description :deep(li + li)::before {
    content: " • ";
}
.card-description :deep(p + p)::before {
    content: " ";
}
</style>
