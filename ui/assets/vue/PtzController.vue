<template>
    <div
        class="ptz-controller absolute z-10 bottom-5 left-5 bg-slate-800/70 rounded-2xl shadow-xl p-3 select-none"
    >
        <div v-if="capabilities.pan_tilt" class="grid grid-cols-3 gap-1 w-32">
            <div />
            <button
                class="ptz-btn"
                @mousedown="move({ tilt: 1 })"
                @mouseup="stop"
                @mouseleave="stop"
                @touchstart.prevent="move({ tilt: 1 })"
                @touchend.prevent="stop"
            >
                <i class="fa-solid fa-chevron-up"></i>
            </button>
            <div />

            <button
                class="ptz-btn"
                @mousedown="move({ pan: -1 })"
                @mouseup="stop"
                @mouseleave="stop"
                @touchstart.prevent="move({ pan: -1 })"
                @touchend.prevent="stop"
            >
                <i class="fa-solid fa-chevron-left"></i>
            </button>
            <button
                v-if="capabilities.home"
                class="ptz-btn"
                title="Go to home position"
                @click="home"
            >
                <i class="fa-solid fa-house text-xs"></i>
            </button>
            <div v-else />
            <button
                class="ptz-btn"
                @mousedown="move({ pan: 1 })"
                @mouseup="stop"
                @mouseleave="stop"
                @touchstart.prevent="move({ pan: 1 })"
                @touchend.prevent="stop"
            >
                <i class="fa-solid fa-chevron-right"></i>
            </button>

            <div />
            <button
                class="ptz-btn"
                @mousedown="move({ tilt: -1 })"
                @mouseup="stop"
                @mouseleave="stop"
                @touchstart.prevent="move({ tilt: -1 })"
                @touchend.prevent="stop"
            >
                <i class="fa-solid fa-chevron-down"></i>
            </button>
            <div />
        </div>

        <div
            v-if="capabilities.zoom || (capabilities.home && !capabilities.pan_tilt)"
            class="flex justify-center gap-1"
            :class="{ 'mt-2': capabilities.pan_tilt }"
        >
            <button
                v-if="capabilities.home && !capabilities.pan_tilt"
                class="ptz-btn"
                title="Go to home position"
                @click="home"
            >
                <i class="fa-solid fa-house text-xs"></i>
            </button>
            <button
                v-if="capabilities.zoom"
                class="ptz-btn"
                @mousedown="move({ zoom: 1 })"
                @mouseup="stop"
                @mouseleave="stop"
                @touchstart.prevent="move({ zoom: 1 })"
                @touchend.prevent="stop"
            >
                <i class="fa-solid fa-plus"></i>
            </button>
            <button
                v-if="capabilities.zoom"
                class="ptz-btn"
                @mousedown="move({ zoom: -1 })"
                @mouseup="stop"
                @mouseleave="stop"
                @touchstart.prevent="move({ zoom: -1 })"
                @touchend.prevent="stop"
            >
                <i class="fa-solid fa-minus"></i>
            </button>
        </div>
    </div>
</template>

<script>
import { defineComponent } from "vue";

export default defineComponent({
    props: {
        capabilities: {
            type: Object,
            required: true,
        },
    },
    emits: ["move", "stop", "home"],
    methods: {
        move(direction) {
            this.$emit("move", direction);
        },
        stop() {
            this.$emit("stop");
        },
        home() {
            this.$emit("home");
        },
    },
});
</script>

<style lang="scss" scoped>
.ptz-controller {
    .ptz-btn {
        @apply bg-gray-100 dark:bg-gray-700 text-gray-700 dark:text-white w-9 h-9 flex items-center justify-center rounded hover:bg-gray-200 dark:hover:bg-gray-600 transition-colors;

        &:disabled {
            @apply opacity-40 cursor-default;
        }
    }
}
</style>
