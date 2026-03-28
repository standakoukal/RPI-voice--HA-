#!/bin/bash
# ReSpeaker 2-Mic HAT v2 + Wyoming Satellite — Full Setup Script
# Installs and configures Wyoming Satellite, Snapclient, LEDs,
# mute button, PulseAudio mixing, and audio ducking.
# Run as: bash setup.sh

set -e

# ─── Configuration ────────────────────────────────────────────────────────────
USERNAME="your_username"                          # Pi username
SATELLITE_NAME="RPI Voice Satellite"     # Name shown in Home Assistant
SNAPCLIENT_HOST="192.168.x.x"           # Your Snapserver/HA IP
DUCK_VOLUME="50%"                        # Music volume when ducked (wake word)
LED_BRIGHTNESS="31"                      # LED brightness 1-31
WAKE_WORD="ok_nabu"                      # Wake word model name
# ──────────────────────────────────────────────────────────────────────────────

WYOMING_DIR="/home/$USERNAME/wyoming-satellite"
OPENWAKEWORD_DIR="/home/$USERNAME/wyoming-openwakeword"
EXAMPLES_DIR="$WYOMING_DIR/examples"
VENV="$EXAMPLES_DIR/.venv"

echo "==> ReSpeaker 2-Mic HAT v2 + Wyoming Satellite Setup"
echo "    User:      $USERNAME"
echo "    Satellite: $SATELLITE_NAME"
echo "    Snapserver: $SNAPCLIENT_HOST"
echo ""

# ─── 1. ReSpeaker HAT driver ──────────────────────────────────────────────────
echo "[1/14] Checking ReSpeaker HAT driver..."
if arecord -l 2>/dev/null | grep -q "seeed2micvoicec"; then
    echo "       Driver already active, skipping."
else
    echo "       Installing ReSpeaker driver (requires reboot)..."
    sudo apt-get update -qq
    sudo apt-get install -y git make device-tree-compiler

    DTOVERLAY_DIR=$(mktemp -d)
    git clone --depth=1 https://github.com/Seeed-Studio/seeed-linux-dtoverlays.git "$DTOVERLAY_DIR"
    cd "$DTOVERLAY_DIR"
    make overlays/rpi/respeaker-2mic-v2_0-overlay.dtbo
    sudo cp overlays/rpi/respeaker-2mic-v2_0-overlay.dtbo /boot/firmware/overlays/respeaker-2mic-v2_0.dtbo
    rm -rf "$DTOVERLAY_DIR"

    if ! grep -q "dtoverlay=respeaker-2mic-v2_0" /boot/firmware/config.txt; then
        echo "dtoverlay=respeaker-2mic-v2_0" | sudo tee -a /boot/firmware/config.txt
    fi

    echo ""
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║  ReSpeaker driver installed. A reboot is required.      ║"
    echo "║  After rebooting, re-run this script to continue setup. ║"
    echo "║                                                          ║"
    echo "║  sudo reboot                                             ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    exit 0
fi

# ─── 2. System packages ───────────────────────────────────────────────────────
echo "[2/14] Installing system packages..."
sudo apt-get update -qq
sudo apt-get install -y \
    git \
    python3-venv \
    python3-spidev \
    python3-gpiozero \
    pulseaudio \
    snapclient \
    alsa-utils

# ─── 3. Enable SPI ────────────────────────────────────────────────────────────
echo "[3/14] Enabling SPI interface..."
sudo raspi-config nonint do_spi 0
echo "       SPI enabled."

# ─── 4. Install Wyoming Satellite ────────────────────────────────────────────
echo "[4/14] Installing Wyoming Satellite..."
if [ -d "$WYOMING_DIR" ]; then
    echo "       Found existing install at $WYOMING_DIR, pulling latest..."
    git -C "$WYOMING_DIR" pull --ff-only
else
    git clone https://github.com/rhasspy/wyoming-satellite.git "$WYOMING_DIR"
fi

cd "$WYOMING_DIR"
python3 -m venv .venv
.venv/bin/pip3 install --upgrade pip wheel setuptools -q
.venv/bin/pip3 install -e . -q

# ─── 5. Install wyoming-openwakeword ─────────────────────────────────────────
echo "[5/14] Installing wyoming-openwakeword..."
if [ -d "$OPENWAKEWORD_DIR" ]; then
    echo "       Found existing install at $OPENWAKEWORD_DIR, pulling latest..."
    git -C "$OPENWAKEWORD_DIR" pull --ff-only
else
    git clone https://github.com/rhasspy/wyoming-openwakeword.git "$OPENWAKEWORD_DIR"
fi

cd "$OPENWAKEWORD_DIR"
python3 -m venv .venv
.venv/bin/pip3 install --upgrade pip wheel setuptools -q
.venv/bin/pip3 install -e . -q

# ─── 6. Python venv for LED/button service ───────────────────────────────────
echo "[6/14] Setting up Python venv for LED/button service..."
cd "$EXAMPLES_DIR"
python3 -m venv --system-site-packages .venv
$VENV/bin/pip3 install --upgrade pip wheel setuptools -q
$VENV/bin/pip3 install 'wyoming==1.5.2' -q

# ─── 6. Write modified 2mic_service.py ───────────────────────────────────────
echo "[7/14] Writing 2mic_service.py (LEDs + mute button)..."
cat > "$EXAMPLES_DIR/2mic_service.py" << 'PYEOF'
#!/usr/bin/env python3
"""Controls the LEDs on the ReSpeaker 2mic HAT."""
import argparse
import asyncio
from datetime import datetime
import logging
import math
import subprocess
import time
from functools import partial
from math import ceil
from typing import Optional, Tuple

import gpiozero
import spidev
from wyoming.asr import Transcript
from wyoming.event import Event
from wyoming.satellite import (
    RunSatellite,
    SatelliteConnected,
    SatelliteDisconnected,
    StreamingStarted,
    StreamingStopped,
)
from wyoming.server import AsyncEventHandler, AsyncServer
from wyoming.vad import VoiceStarted
from wyoming.wake import Detection

_LOGGER = logging.getLogger()

NUM_LEDS = 3
LEDS_GPIO = 12
BUTTON_GPIO = 17
RGB_MAP = {
    "rgb": [3, 2, 1],
    "rbg": [3, 1, 2],
    "grb": [2, 3, 1],
    "gbr": [2, 1, 3],
    "brg": [1, 3, 2],
    "bgr": [1, 2, 3],
}

_is_muted = False
_pulse_task: Optional[asyncio.Task] = None
_rgb_cycle_task: Optional[asyncio.Task] = None
_leds_ref: Optional["APA102"] = None
_loop_ref: Optional[asyncio.AbstractEventLoop] = None


def _is_night() -> bool:
    """Return True between 20:00 and 07:00."""
    hour = datetime.now().hour
    return hour >= 20 or hour < 7


async def pulse_rgb_cycle() -> None:
    """Cycle each LED through R, G, B with smooth pulsing."""
    colors = [(255, 0, 0), (0, 255, 0), (0, 0, 255)]
    step = 0.0
    while True:
        brightness = (math.sin(step) + 1) / 2
        if _leds_ref is not None:
            for i in range(NUM_LEDS):
                r, g, b = colors[(i + int(step / math.pi)) % 3]
                _leds_ref.set_pixel(i, int(r * brightness), int(g * brightness), int(b * brightness))
            _leds_ref.show()
        step += 0.05
        await asyncio.sleep(0.03)


async def pulse_red() -> None:
    """Slowly pulse red while muted."""
    step = 0.0
    while True:
        brightness = int((math.sin(step) + 1) / 2 * 255)
        if _leds_ref is not None:
            for i in range(NUM_LEDS):
                _leds_ref.set_pixel(i, brightness, 0, 0)
            _leds_ref.show()
        step += 0.05
        await asyncio.sleep(0.05)


async def toggle_mute() -> None:
    global _is_muted, _pulse_task

    _is_muted = not _is_muted
    action = "nocap" if _is_muted else "cap"

    result = subprocess.run(
        ["amixer", "-D", "hw:CARD=seeed2micvoicec", "sset", "PGA", action],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        _LOGGER.error("amixer error: %s", result.stderr)
        _is_muted = not _is_muted  # revert
        return

    _LOGGER.info("Microphone %s", "muted" if _is_muted else "unmuted")

    if _is_muted:
        _pulse_task = asyncio.ensure_future(pulse_red())
    else:
        if _pulse_task is not None:
            _pulse_task.cancel()
            _pulse_task = None
        if _leds_ref is not None:
            for i in range(NUM_LEDS):
                _leds_ref.set_pixel(i, 0, 0, 0)
            _leds_ref.show()


def on_button_press() -> None:
    if _loop_ref is not None:
        asyncio.run_coroutine_threadsafe(toggle_mute(), _loop_ref)


async def main() -> None:
    global _leds_ref, _loop_ref

    parser = argparse.ArgumentParser()
    parser.add_argument("--uri", required=True, help="unix:// or tcp://")
    parser.add_argument("--debug", action="store_true", help="Log DEBUG messages")
    parser.add_argument(
        "--led-brightness",
        type=int,
        choices=range(1, 32),
        default=31,
        help="LED brightness (integer from 1 to 31)",
    )
    args = parser.parse_args()

    logging.basicConfig(level=logging.DEBUG if args.debug else logging.INFO)
    _LOGGER.debug(args)

    _loop_ref = asyncio.get_event_loop()

    led_power = gpiozero.LED(LEDS_GPIO, active_high=False)
    led_power.on()

    leds = APA102(num_led=NUM_LEDS, global_brightness=args.led_brightness)
    _leds_ref = leds

    button = gpiozero.Button(BUTTON_GPIO, pull_up=True, bounce_time=0.1)
    button.when_pressed = on_button_press
    _LOGGER.info("Mute button ready on GPIO %d", BUTTON_GPIO)

    _LOGGER.info("Ready")

    server = AsyncServer.from_uri(args.uri)

    try:
        await server.run(partial(LEDsEventHandler, args, leds))
    except KeyboardInterrupt:
        pass
    finally:
        leds.cleanup()
        led_power.off()


# -----------------------------------------------------------------------------

_BLACK = (0, 0, 0)
_WHITE = (255, 255, 255)
_RED = (255, 0, 0)
_YELLOW = (255, 255, 0)
_BLUE = (0, 0, 255)
_GREEN = (0, 255, 0)


class LEDsEventHandler(AsyncEventHandler):
    """Event handler for clients."""

    def __init__(
        self,
        cli_args: argparse.Namespace,
        leds: "APA102",
        *args,
        **kwargs,
    ) -> None:
        super().__init__(*args, **kwargs)

        self.cli_args = cli_args
        self.client_id = str(time.monotonic_ns())
        self.leds = leds

        _LOGGER.debug("Client connected: %s", self.client_id)

    async def handle_event(self, event: Event) -> bool:
        _LOGGER.debug(event)

        if _is_muted:
            return True

        if StreamingStarted.is_type(event.type):
            if not _is_night():
                self.color(_GREEN)
        elif Detection.is_type(event.type):
            self.color(_BLUE)
            await asyncio.sleep(1.0)
        elif VoiceStarted.is_type(event.type):
            self.color(_YELLOW)
        elif Transcript.is_type(event.type):
            self._start_rgb_cycle()
            return True
        elif StreamingStopped.is_type(event.type):
            self._stop_rgb_cycle()
            for _ in range(3):
                self.color(_YELLOW)
                await asyncio.sleep(0.15)
                self.color(_BLACK)
                await asyncio.sleep(0.15)
            self._idle_color()
        elif RunSatellite.is_type(event.type):
            self._idle_color()
        elif SatelliteConnected.is_type(event.type):
            for _ in range(3):
                self.color(_GREEN)
                await asyncio.sleep(0.3)
                self.color(_BLACK)
                await asyncio.sleep(0.3)
        elif SatelliteDisconnected.is_type(event.type):
            self.color(_RED)

        return True

    def _idle_color(self) -> None:
        if _is_night():
            self.color(_BLACK)
        else:
            self.color(_GREEN)

    def _start_rgb_cycle(self) -> None:
        global _rgb_cycle_task
        if _rgb_cycle_task is None:
            _rgb_cycle_task = asyncio.ensure_future(pulse_rgb_cycle())

    def _stop_rgb_cycle(self) -> None:
        global _rgb_cycle_task
        if _rgb_cycle_task is not None:
            _rgb_cycle_task.cancel()
            _rgb_cycle_task = None

    def color(self, rgb: Tuple[int, int, int]) -> None:
        for i in range(NUM_LEDS):
            self.leds.set_pixel(i, rgb[0], rgb[1], rgb[2])
        self.leds.show()


# -----------------------------------------------------------------------------


class APA102:
    """
    Driver for APA102 LEDS (aka "DotStar").
    (c) Martin Erzberger 2016-2017
    """

    MAX_BRIGHTNESS = 0b11111
    LED_START = 0b11100000

    def __init__(
        self,
        num_led,
        global_brightness,
        order="rgb",
        bus=0,
        device=1,
        max_speed_hz=8000000,
    ):
        self.num_led = num_led
        order = order.lower()
        self.rgb = RGB_MAP.get(order, RGB_MAP["rgb"])
        if global_brightness > self.MAX_BRIGHTNESS:
            self.global_brightness = self.MAX_BRIGHTNESS
        else:
            self.global_brightness = global_brightness
        _LOGGER.debug("LED brightness: %d", self.global_brightness)

        self.leds = [self.LED_START, 0, 0, 0] * self.num_led
        self.spi = spidev.SpiDev()
        self.spi.open(bus, device)
        if max_speed_hz:
            self.spi.max_speed_hz = max_speed_hz

    def clock_start_frame(self):
        self.spi.xfer2([0] * 4)

    def clock_end_frame(self):
        self.spi.xfer2([0xFF] * 4)

    def set_pixel(self, led_num, red, green, blue, bright_percent=100):
        if led_num < 0:
            return
        if led_num >= self.num_led:
            return
        brightness = int(ceil(bright_percent * self.global_brightness / 100.0))
        ledstart = (brightness & 0b00011111) | self.LED_START
        start_index = 4 * led_num
        self.leds[start_index] = ledstart
        self.leds[start_index + self.rgb[0]] = red
        self.leds[start_index + self.rgb[1]] = green
        self.leds[start_index + self.rgb[2]] = blue

    def set_pixel_rgb(self, led_num, rgb_color, bright_percent=100):
        self.set_pixel(
            led_num,
            (rgb_color & 0xFF0000) >> 16,
            (rgb_color & 0x00FF00) >> 8,
            rgb_color & 0x0000FF,
            bright_percent,
        )

    def rotate(self, positions=1):
        cutoff = 4 * (positions % self.num_led)
        self.leds = self.leds[cutoff:] + self.leds[:cutoff]

    def show(self):
        self.clock_start_frame()
        data = list(self.leds)
        while data:
            self.spi.xfer2(data[:32])
            data = data[32:]
        self.clock_end_frame()

    def cleanup(self):
        self.spi.close()


# -----------------------------------------------------------------------------

if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
PYEOF

# ─── 7. Systemd service for LEDs ─────────────────────────────────────────────
echo "[8/14] Creating 2mic_leds.service..."
sudo tee /etc/systemd/system/2mic_leds.service > /dev/null << EOF
[Unit]
Description=2Mic LEDs

[Service]
Type=simple
ExecStart=$VENV/bin/python3 2mic_service.py --uri 'tcp://127.0.0.1:10500' --led-brightness $LED_BRIGHTNESS
WorkingDirectory=$EXAMPLES_DIR
Restart=always
RestartSec=1

[Install]
WantedBy=default.target
EOF

# ─── 8. PulseAudio system mode ───────────────────────────────────────────────
echo "[9/14] Configuring PulseAudio in system mode..."

sudo tee /etc/systemd/system/pulseaudio.service > /dev/null << 'EOF'
[Unit]
Description=PulseAudio System-Wide Daemon
After=sound.target

[Service]
Type=notify
ExecStart=/usr/bin/pulseaudio --system --realtime --disallow-exit --no-cpu-limit
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

sudo mkdir -p /etc/pulse/system.pa.d
sudo tee /etc/pulse/system.pa.d/seeed2mic.pa > /dev/null << 'EOF'
set-default-sink alsa_output.platform-soc_sound.stereo-fallback
set-default-source alsa_input.platform-soc_sound.stereo-fallback
EOF

sudo adduser "$USERNAME" pulse-access
sudo adduser _snapclient pulse-access

# ─── 9. Audio ducking scripts ─────────────────────────────────────────────────
echo "[10/14] Creating audio ducking scripts..."
cat > "$WYOMING_DIR/duck.sh" << EOF
#!/bin/bash
export PULSE_SERVER=unix:/run/pulse/native
for i in \$(pactl list sink-inputs short | awk '{print \$1}'); do
    if pactl list sink-inputs | grep -A 35 "Sink Input #\$i" | grep -q "snapclient"; then
        pactl set-sink-input-volume "\$i" $DUCK_VOLUME
    fi
done
EOF

cat > "$WYOMING_DIR/unduck.sh" << EOF
#!/bin/bash
export PULSE_SERVER=unix:/run/pulse/native
for i in \$(pactl list sink-inputs short | awk '{print \$1}'); do
    if pactl list sink-inputs | grep -A 35 "Sink Input #\$i" | grep -q "snapclient"; then
        pactl set-sink-input-volume "\$i" 100%
    fi
done
EOF

chmod +x "$WYOMING_DIR/duck.sh" "$WYOMING_DIR/unduck.sh"

# ─── 10. Snapclient config ────────────────────────────────────────────────────
echo "[11/14] Configuring Snapclient..."
sudo tee /etc/default/snapclient > /dev/null << EOF
SNAPCLIENT_OPTS="--host $SNAPCLIENT_HOST --player pulse --sampleformat 44100:16:*"
PULSE_SERVER=unix:/run/pulse/native
EOF

sudo mkdir -p /etc/systemd/system/snapclient.service.d
sudo tee /etc/systemd/system/snapclient.service.d/override.conf > /dev/null << 'EOF'
[Service]
SupplementaryGroups=pulse-access
EOF

# ─── 11. Sound files for wake/done chimes ───────────────────────────────────
echo "[12/14] Downloading wake/done sound files..."
SOUNDS_DIR="$WYOMING_DIR/sounds"
mkdir -p "$SOUNDS_DIR"

SOUNDS_BASE="https://raw.githubusercontent.com/rhasspy/wyoming-satellite/master/sounds"
for wav in awake.wav done.wav; do
    if [ ! -f "$SOUNDS_DIR/$wav" ]; then
        wget -q -O "$SOUNDS_DIR/$wav" "$SOUNDS_BASE/$wav" \
            && echo "       Downloaded $wav" \
            || echo "       WARNING: Failed to download $wav"
    else
        echo "       $wav already exists, skipping."
    fi
done

# ─── 12. openwakeword service ────────────────────────────────────────────────
echo "[12/14] Creating wyoming-openwakeword.service..."
sudo tee /etc/systemd/system/wyoming-openwakeword.service > /dev/null << EOF
[Unit]
Description=Wyoming openWakeWord
After=network.target

[Service]
Type=simple
User=$USERNAME
WorkingDirectory=$OPENWAKEWORD_DIR
ExecStart=$OPENWAKEWORD_DIR/.venv/bin/python3 -m wyoming_openwakeword \\
  --uri tcp://127.0.0.1:10400 \\
  --preload-model "$WAKE_WORD"
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# ─── 13. Wyoming satellite service ───────────────────────────────────────────
echo "[13/14] Creating wyoming-satellite.service..."
sudo tee /etc/systemd/system/wyoming-satellite.service > /dev/null << EOF
[Unit]
Description=Wyoming Satellite
After=network.target wyoming-openwakeword.service
Requires=2mic_leds.service wyoming-openwakeword.service

[Service]
Type=simple
User=$USERNAME
WorkingDirectory=$WYOMING_DIR
Environment=PULSE_SERVER=unix:/run/pulse/native
ExecStart=$WYOMING_DIR/.venv/bin/python3 -m wyoming_satellite \\
  --name "$SATELLITE_NAME" \\
  --uri tcp://0.0.0.0:10700 \\
  --mic-command "arecord -D pulse -r 16000 -c 1 -f S16_LE -t raw" \\
  --snd-command "aplay -D pulse -r 22050 -c 1 -f S16_LE -t raw" \\
  --wake-uri tcp://127.0.0.1:10400 \\
  --wake-word-name "$WAKE_WORD" \\
  --event-uri tcp://127.0.0.1:10500 \\
  --awake-wav "$WYOMING_DIR/sounds/awake.wav" \\
  --done-wav "$WYOMING_DIR/sounds/done.wav" \\
  --detection-command "$WYOMING_DIR/duck.sh" \\
  --tts-played-command "$WYOMING_DIR/unduck.sh"
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# ─── Enable and start services ────────────────────────────────────────────────
echo ""
echo "==> Enabling and starting services..."
sudo systemctl daemon-reload
sudo systemctl enable --now pulseaudio.service
sudo systemctl enable --now 2mic_leds.service
sudo systemctl enable --now wyoming-openwakeword.service
sudo systemctl enable wyoming-satellite.service snapclient.service

echo ""
echo "==> Setting PulseAudio default sink/source..."
sleep 2  # Give PulseAudio a moment to start
PULSE_SERVER=unix:/run/pulse/native pactl set-default-sink alsa_output.platform-soc_sound.stereo-fallback || true
PULSE_SERVER=unix:/run/pulse/native pactl set-default-source alsa_input.platform-soc_sound.stereo-fallback || true

sudo systemctl restart wyoming-satellite.service snapclient.service

echo ""
echo "==> Done! Service status:"
sudo systemctl status pulseaudio.service wyoming-openwakeword.service wyoming-satellite.service 2mic_leds.service snapclient.service --no-pager -l

echo ""
echo "╔══════════════════════════════════════════════════════════╗"
echo "║  Next step: add the satellite to Home Assistant          ║"
echo "║  Settings > Devices & Services > Add Integration        ║"
echo "║  Search for 'Wyoming Protocol'                           ║"
echo "║  Host: $(hostname -I | awk '{print $1}'), Port: 10700                       ║"
echo "╚══════════════════════════════════════════════════════════╝"
