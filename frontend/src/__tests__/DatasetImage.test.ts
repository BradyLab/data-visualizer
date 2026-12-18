// Component tests for DatasetImage: the image (cover or preview) comes from the file store, with a fallback block when there is none
import { beforeEach, describe, expect, it, vi } from "vitest";
import { createPinia, setActivePinia } from "pinia";
import { mount } from "@vue/test-utils";
import { createVuetify } from "vuetify";
import DatasetImage from "@src/components/DatasetImage.vue";
import { useFileStore } from "@src/stores/file";
import { fileApi } from "@src/api/file";
import { FileTypes } from "@commons/file";

vi.mock("@src/api/file", () => ({ fileApi: { getImage: vi.fn() } }));
vi.mock("@src/stores/socket", () => ({ useSocketStore: () => ({ on: vi.fn(), socket: null }) }));

// ResizeObserver is missing in jsdom and v-img uses it
vi.stubGlobal(
    "ResizeObserver",
    class {
        observe() {}
        unobserve() {}
        disconnect() {}
    }
);

const render = () => mount(DatasetImage, { props: { datasetId: "d1", height: 120 }, global: { plugins: [createVuetify()] } });

beforeEach(() => {
    vi.resetAllMocks();
    setActivePinia(createPinia());
});

describe("DatasetImage", () => {
    it("asks the file store for the cover on mount", () => {
        vi.mocked(fileApi.getImage).mockResolvedValue(null);
        render();
        expect(fileApi.getImage).toHaveBeenCalledWith("d1", "COVER");
    });

    it("shows the fallback block, sized by height, when the dataset has no cover", async () => {
        vi.mocked(fileApi.getImage).mockResolvedValue(null);
        const wrapper = render();
        await vi.waitFor(() => expect(useFileStore().images["COVER:d1"]).toBeNull());
        const fallback = wrapper.find(".image-fallback");
        expect(fallback.exists()).toBe(true);
        expect((fallback.element as HTMLElement).style.height).toBe("120px");
    });

    it("keeps the fallback when the cover request fails", async () => {
        vi.mocked(fileApi.getImage).mockRejectedValue(new Error("nope"));
        const wrapper = render();
        await vi.waitFor(() => expect(fileApi.getImage).toHaveBeenCalled());
        expect(wrapper.find(".image-fallback").exists()).toBe(true);
    });

    it("renders the image once a cover is cached", async () => {
        // Never answers, so the pending request cannot overwrite the cover set below
        vi.mocked(fileApi.getImage).mockReturnValue(new Promise(() => {}));
        const wrapper = render();
        useFileStore().images["COVER:d1"] = "blob:cover";
        await wrapper.vm.$nextTick();
        expect(wrapper.find(".image-fallback").exists()).toBe(false);
        expect(wrapper.findComponent({ name: "VImg" }).exists()).toBe(true);
    });

    it("loads the image of the given type, and shows nothing for a missing one when there is no height", async () => {
        vi.mocked(fileApi.getImage).mockResolvedValue(null);
        const wrapper = mount(DatasetImage, {
            props: { datasetId: "d1", type: FileTypes.PREVIEW },
            global: { plugins: [createVuetify()] },
        });
        await vi.waitFor(() => expect(useFileStore().images["PREVIEW:d1"]).toBeNull());
        expect(fileApi.getImage).toHaveBeenCalledWith("d1", FileTypes.PREVIEW);
        expect(wrapper.find(".image-fallback").exists()).toBe(false);
        expect(wrapper.findComponent({ name: "VImg" }).exists()).toBe(false);
    });

    it("describes the image with the given alt text", async () => {
        vi.mocked(fileApi.getImage).mockReturnValue(new Promise(() => {}));
        const wrapper = mount(DatasetImage, {
            props: { datasetId: "d1", type: FileTypes.PREVIEW, alt: "Preview of the plots" },
            global: { plugins: [createVuetify()] },
        });
        useFileStore().images["PREVIEW:d1"] = "blob:preview";
        await wrapper.vm.$nextTick();
        expect(wrapper.findComponent({ name: "VImg" }).props("alt")).toBe("Preview of the plots");
    });
});
