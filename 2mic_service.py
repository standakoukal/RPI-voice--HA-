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
            return True  # Let the pulse task handle LEDs while muted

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
