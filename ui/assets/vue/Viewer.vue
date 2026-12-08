<template>
    <ECol
        v-resize-observer="handleResize"
        class="dashboard-viewer e-h-full e-p-0 overflow-hidden"
    >
        <ERow
            ref="topMenu"
            justify="between"
            align-content="center"
            class="top-bar bg-white border-b border-gray-200 dark:bg-gray-900 dark:border-gray-700 px-3 py-2 items-center gap-2"
        >
            <ECol class="e-p-0" cols="5">
                <ERow class="items-center gap-2">
                    <select
                        :value="device.id"
                        id="device_form_id"
                        name="devices"
                        class="text-sm bg-white dark:bg-gray-800 text-gray-700 dark:text-white border border-gray-200 dark:border-gray-600 rounded-md px-3 py-1.5 h-9 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-transparent hover:bg-gray-50 dark:hover:bg-gray-700 cursor-pointer transition-colors"
                        @input="
                            $emit('switch_device', {
                                device: $event.target.value,
                            })
                        "
                    >
                        <option
                            v-for="device in devices"
                            :key="device.id"
                            :value="device.id"
                        >
                            {{ device.name }}
                        </option>
                    </select>
                    <select
                        :value="stream"
                        name="streams"
                        class="text-sm bg-white dark:bg-gray-800 text-gray-700 dark:text-white border border-gray-200 dark:border-gray-600 rounded-md px-3 py-1.5 h-9 focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-transparent hover:bg-gray-50 dark:hover:bg-gray-700 cursor-pointer transition-colors"
                        @input="
                            $emit('switch_stream', {
                                stream: $event.target.value,
                            })
                        "
                    >
                        <option
                            v-for="stream in streams"
                            :key="stream.value"
                            :value="stream.value"
                        >
                            {{ stream.name }}
                        </option>
                    </select>
                </ERow>
            </ECol>
            <ETooltip v-if="liveViewEnabled" position="bottom" :text="!startDate ? 'Currently watching live' : 'Jump to live edge'">
                <button
                    :class="!startDate
                        ? 'bg-red-500 border border-red-600 text-white hover:bg-red-600 h-9 px-3 flex items-center gap-2 rounded-md transition-colors text-sm font-semibold'
                        : 'bg-gray-50 dark:bg-gray-800 border border-red-300 dark:border-red-700 text-red-600 dark:text-red-400 hover:bg-red-50 dark:hover:bg-red-900/20 h-9 px-3 flex items-center gap-2 rounded-md transition-colors text-sm font-semibold'"
                    @click="$emit('load-recording', { timestamp: null })"
                >
                    <EPulsatingDot :size="8" :color="!startDate ? '#ffffff' : '#ef4444'" />
                    <span>{{ !startDate ? 'LIVE' : 'Go Live' }}</span>
                </button>
            </ETooltip>
            <ECol class="e-p-0" cols="5">
                <ERow
                    class="right-buttons items-center gap-2"
                    align-content="center"
                    justify="end"
                >
                    <ETooltip
                        v-if="liveViewEnabled"
                        position="bottom"
                        text="Download current snapshot"
                    >
                        <button
                            class="bg-gray-50 dark:bg-gray-800 border border-gray-200 dark:border-gray-600 h-9 text-gray-700 dark:text-white px-4 flex items-center rounded-md hover:bg-gray-100 dark:hover:bg-gray-600 transition-colors text-sm font-medium"
                            @click="downloadSnapshot"
                        >
                            <EIcon icon="camera" size="xl" class="e-mt-1" />
                        </button>
                    </ETooltip>
                    <ETooltip position="bottom" text="Download footage">
                        <button
                            class="bg-gray-50 dark:bg-gray-800 border border-gray-200 dark:border-gray-600 h-9 text-gray-700 dark:text-white px-4 flex items-center rounded-md hover:bg-gray-100 dark:hover:bg-gray-600 transition-colors text-sm font-medium"
                            @click="$emit('show-download-modal')"
                        >
                            <EIcon icon="download" size="xl" class="e-mt-1" />
                        </button>
                    </ETooltip>
                </ERow>
            </ECol>
        </ERow>
        <ELayout ref="mainLayout" :height="height">
            <template #main>
                <!-- stats  -->
                <div
                    v-if="isStreamShown"
                    class="absolute z-10 top-5 left-5 max-w-sm bg-slate-800/70 rounded-2xl shadow-xl p-2"
                >
                    <div
                        class="grid grid-cols-1 sm:grid-cols-2 gap-x-1 gap-y-1"
                    >
                        <div class="flex flex-col p-1">
                            <span class="text-sm text-gray-400 font-medium mb-0"
                                >Resolution</span
                            >
                            <span
                                id="resolution"
                                class="text-base text-gray-100 font-semibold"
                                >{{ stats.resolution }}</span
                            >
                        </div>

                        <div class="flex flex-col p-1">
                            <span class="text-sm text-gray-400 font-medium mb-0"
                                >Bitrate</span
                            >
                            <span
                                id="bitrate"
                                class="text-base text-gray-100 font-semibold"
                                >{{ bitrate }}</span
                            >
                        </div>

                        <div class="flex flex-col p-1">
                            <span class="text-sm text-gray-400 font-medium mb-0"
                                >Bandwidth</span
                            >
                            <span
                                id="bandwidth"
                                class="text-base text-gray-100 font-semibold"
                                >{{ stats.bandwidth }}</span
                            >
                        </div>

                        <div class="flex flex-col p-1">
                            <span class="text-sm text-gray-400 font-medium mb-0"
                                >Available Levels</span
                            >
                            <span
                                id="frameRate"
                                class="text-base text-gray-100 font-semibold"
                                >{{ stats.availableLevels }}</span
                            >
                        </div>

                        <div class="flex flex-col p-1">
                            <span class="text-sm text-gray-400 font-medium mb-0"
                                >Total Video Frames</span
                            >
                            <span
                                id="totalVideoFrames"
                                class="text-base text-gray-100 font-semibold"
                                >{{ stats.totalVideoFrames }}</span
                            >
                        </div>

                        <div class="flex flex-col p-1">
                            <span class="text-sm text-gray-400 font-medium mb-0"
                                >Corrupted Frames</span
                            >
                            <span
                                id="decodedFrames"
                                class="text-base text-gray-100 font-semibold"
                                >{{ stats.corruptedFrames }}</span
                            >
                        </div>

                        <div class="flex flex-col p-1">
                            <span class="text-sm text-gray-400 font-medium mb-0"
                                >Dropped Frames</span
                            >
                            <span
                                id="droppedFrames"
                                class="text-base text-gray-100 font-semibold"
                                >{{ stats.droppedFrames }}</span
                            >
                        </div>

                        <!-- Codec -->
                        <div class="flex flex-col p-1">
                            <span class="text-sm text-gray-400 font-medium mb-0"
                                >Codec</span
                            >
                            <span
                                id="codec"
                                class="text-base text-gray-100 font-semibold"
                                >{{ stats.codec }}</span
                            >
                        </div>
                    </div>
                </div>
                <PtzController
                    v-if="isPtzShown && ptzCapabilities"
                    :capabilities="ptzCapabilities"
                    @move="$emit('ptz-move', $event)"
                    @stop="$emit('ptz-stop')"
                    @home="$emit('ptz-home')"
                />
                <EVideoPlayer
                    id="main"
                    v-if="liveViewEnabled"
                    ref="videoPlayer"
                    :sources="[
                        {
                            src: url,
                        },
                    ]"
                    is-hls
                    is-zoomable
                    :pause-on-click="false"
                    :video-options="videoOptions"
                    :hls-options="{
                        liveSyncDurationCount: 3,
                        liveMaxLatencyDurationCount: 6,
                        manifestLoadingTimeOut: 60000,
                    }"
                />

                <div
                    v-else
                    class="relative rounded-tr rounded-tl text-center bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-200 w-full h-full flex flex-col justify-center items-center gap-3"
                >
                    <svg xmlns="http://www.w3.org/2000/svg" class="w-12 h-12 text-gray-400 dark:text-gray-500" fill="none" viewBox="0 0 24 24" stroke="currentColor" stroke-width="1.5">
                        <path stroke-linecap="round" stroke-linejoin="round" d="M15.75 10.5l4.72-4.72a.75.75 0 011.28.53v11.38a.75.75 0 01-1.28.53l-4.72-4.72M4.5 18.75h9a2.25 2.25 0 002.25-2.25v-9a2.25 2.25 0 00-2.25-2.25h-9A2.25 2.25 0 002.25 7.5v9a2.25 2.25 0 002.25 2.25z" />
                        <line x1="3" y1="3" x2="21" y2="21" stroke-width="1.5" />
                    </svg>
                    <p class="text-lg font-medium">{{ liveViewDisabledReason || 'Live view is not available' }}</p>
                </div>
            </template>

            <template #bottom-right>
                <ECol>
                    <div class="mb-2">
                        <button
                            class="bg-gray-100 dark:bg-gray-800 border border-gray-200 dark:border-gray-600 text-gray-700 dark:text-white px-3.5 e-py-2.5 flex items-center hover:bg-gray-200 dark:hover:bg-gray-600 rounded"
                            @click="openStatsTab"
                        >
                            <i class="fa-solid fa-sliders"></i>
                        </button>
                    </div>

                    <div v-if="ptzCapabilities" class="mb-2">
                        <button
                            class="bg-gray-100 dark:bg-gray-800 border border-gray-200 dark:border-gray-600 text-gray-700 dark:text-white px-3.5 e-py-2.5 flex items-center hover:bg-gray-200 dark:hover:bg-gray-600 rounded"
                            @click="togglePtz"
                        >
                            <i class="fa-solid fa-arrows-up-down-left-right"></i>
                        </button>
                    </div>

                    <button
                        class="bg-gray-100 dark:bg-gray-800 border border-gray-200 dark:border-gray-600 text-gray-700 dark:text-white px-3 e-py-1.5 flex items-center hover:bg-gray-200 dark:hover:bg-gray-600 rounded"
                        @click="toggleFullscreen"
                    >
                        <EIcon
                            :icon="isFullScreen ? 'minimize' : 'maximize'"
                            size="xl"
                            class="e-mt-1"
                        />
                    </button>
                </ECol>
            </template>
        </ELayout>
        <Timeline
            ref="timeline"
            :segments="segments"
            @run-clicked="$emit('load-recording', $event)"
        />
    </ECol>
</template>

<script>
import { defineComponent, isProxy, toRaw } from "vue";
import Timeline from "./Timeline.vue";
import PtzController from "./PtzController.vue";
import { makeFullScreen, exitFullScreen } from "@evercam/ui/vue3";
import Hls from "hls.js";

export default defineComponent({
    props: {
        url: {
            type: String,
            default: "",
        },
        poster: {
            type: String,
            default: "",
        },
        segments: {
            type: Array,
            default: () => {
                [];
            },
        },
        devices: {
            type: Array,
            default: () => {
                [];
            },
        },
        streams: {
            type: Array,
            default: () => {
                [];
            },
        },
        stream: {
            type: String,
            default: "",
        },
        device: {
            type: Object,
            default: () => ({}),
        },
        liveViewEnabled: {
            type: Boolean,
            default: false,
        },
        liveViewDisabledReason: {
            type: String,
            default: null,
        },
        ptzCapabilities: {
            type: Object,
            default: null,
        },
        startDate: {
            type: String,
            default: null,
        },
    },
    components: {
        Timeline,
        PtzController,
    },
    computed: {
        videoOptions() {
            return {
                autoplay: true,
                muted: true,
                controls: false,
                poster: this.poster,
            };
        },
    },
    watch: {
        url(value) {
            this.startStreaming(value);
        },
    },

    mounted() {
        this.bindPlayerStats();
    },
    data() {
        return {
            height: 0,
            navElement: null,
            isFullScreen: false,
            isStreamShown: false,
            isPtzShown: false,
            interval: null,
            stats: {
                availableLevels: 0,
                resolution: "",
                bandwidth: "", // rate at which a fragment finish downloading
                totalVideoFrames: 0,
                corruptedFrames: 0,
                droppedFrames: 0,
                codec: "",
                bitrate: "",
            },
        };
    },
    methods: {
        handleResize() {
            const GAP_PX = 8;
            this.height = `${
                document.body.clientHeight -
                    this.$refs.topMenu?.$el.clientHeight -
                    this.getNavHeight() -
                    (this.$refs.timeline?.$el?.clientHeight ?? 0) -
                    GAP_PX
            }px`;
        },
        getNavHeight() {
            if (!this.navElement) {
                this.navElement = document.getElementById("main-nav");
            }

            return this.navElement.clientHeight;
        },
        downloadSnapshot(event) {
            const player = this.$refs.videoPlayer?.$refs.player;
            var canvas = document.createElement("canvas");

            if (!player) {
                return;
            }

            canvas.width = player.videoWidth;
            canvas.height = player.videoHeight;
            canvas
                .getContext("2d")
                .drawImage(player, 0, 0, canvas.width, canvas.height);

            const dataUri = canvas.toDataURL("image/jpeg", 0.7);

            const timestampOfRequest = new Date()
                .toString()
                .split("GMT")[0]
                .trim();

            const link = document.createElement("a");
            link.style.display = "none";
            link.download = `${this.device.name}_${timestampOfRequest}_${this.stream}.png`;
            link.href = dataUri;

            document.body.appendChild(link);
            link.click();

            document.body.removeChild(link);
            canvas
                .getContext("2d")
                .clearRect(0, 0, canvas.width, canvas.height);
        },
        async toggleFullscreen() {
            this.isFullScreen = !this.isFullScreen;
            if (this.isFullScreen) {
                await makeFullScreen(this.$refs.mainLayout.$el);
                setTimeout(
                    () => (this.height = `${window.screen.height}px`),
                    200,
                );
            } else {
                exitFullScreen();
            }
        },
        openStatsTab() {
            this.isStreamShown = !this.isStreamShown;
        },
        togglePtz() {
            this.isPtzShown = !this.isPtzShown;
        },
        startStreaming(streamUrl) {
            const component = this.$refs.videoPlayer;
            component?.player?.destroy();
            component?.initHls(streamUrl);
            this.bindPlayerStats();
        },
        bindPlayerStats() {
            const component = this.$refs.videoPlayer;
            const playerElement = component?.$refs?.player;

            if (playerElement) {
                playerElement._hls = isProxy(component.player)
                    ? toRaw(component.player)
                    : component.player;
                const hls = playerElement._hls;

                hls.on(Hls.Events.FRAG_LOADED, (event, data) => {
                    this.stats.bytes = data.stats.total;
                    const duration = data.frag.duration;
                    this.stats.bytes += data.stats.total;
                });

                hls.on(Hls.Events.LEVEL_LOADED, (event, data) => {
                    const level = hls.levels[data.level];
                    this.stats.bandwidth = convertBitrate(
                        hls.bandwidthEstimate,
                    );
                    this.stats.resolution = `${level.width}x${level.height}`;
                    this.stats.codec = level.videoCodec || level.codecs;
                    this.bitrate = convertBitrate(level.bitrate);
                    this.stats.availableLevels = hls.levels.length;
                    // this.stats.frameRate = level.frameRate;
                    this.stats.resolution = `${hls.levels[data.level].width}x${hls.levels[data.level].height}`;
                });

                // Playback State Events
                setInterval(() => {
                    const quality = playerElement.getVideoPlaybackQuality?.();
                    if (quality) {
                        this.stats.droppedFrames = quality.droppedVideoFrames;
                        this.stats.totalVideoFrames = quality.totalVideoFrames;
                        this.stats.corruptedVideoFrames =
                            quality.corruptedVideoFrames;
                    }
                }, 2000);
            }
        },
    },
});

function convertBitrate(bitRate) {
    const mbpsFactor = 1000 * 1000;
    const bitRateMbps = bitRate / mbpsFactor;

    return bitRateMbps < 1
        ? `${(bitRateMbps * 1000).toFixed(2)} Kbps`
        : `${bitRateMbps.toFixed(2)} Mbps`;
}
</script>

<style lang="scss">
.dashboard-viewer {
    .top-bar {
        min-height: 2.5em;
    }

    .tooltip {
        z-index: 100;
    }

    .right-buttons .tooltip {
        transform: translate(-80%, 0) !important;
    }
}
</style>
