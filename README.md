# RPI Voice Satellite — ReSpeaker 2-Mic HAT v2 Setup

Wyoming Satellite on Raspberry Pi with ReSpeaker 2-Mic HAT v2.
Includes local wake word detection, LED feedback, mute button, wake/done chimes, PulseAudio mixing, and audio ducking.

## Features

| Feature | Details |
|---|---|
| Local wake word | openWakeWord running on-device (default: `ok_nabu`) |
| LEDs | React to Wyoming satellite states with night mode (off 20:00–07:00) |
| Mute button | GPIO 17 toggles mic mute; LEDs pulse red while muted |
| Wake/done chimes | Audio chime on wake word detection and after TTS response |
| Audio mixing | PulseAudio allows TTS and Snapclient music to play simultaneously |
| Audio ducking | Music lowers to 50% on wake word, restores after TTS plays |

### LED States

| State | Color | Pattern |
|---|---|---|
| Idle (day) | Green | Solid |
| Idle (night 20:00–07:00) | Off | — |
| Wake word detected | Blue | 1s flash |
| Listening | Yellow | Solid |
| Processing (transcript) | RGB | Smooth pulsing cycle across all 3 LEDs |
| Pipeline done | Yellow | 3x fast blink, then idle |
| Satellite connected | Green | 3x blink |
| Satellite disconnected | Red | Steady |
| Muted | Red | Slow pulse |

---

## Automated Setup

1. Copy `setup.sh` to your Pi
2. Edit the variables at the top of the script:
   ```bash
   USERNAME="your_username"                    # your Pi username
   SATELLITE_NAME="RPI Voice Satellite" # name shown in Home Assistant
   SNAPCLIENT_HOST="192.168.x.x"      # your Snapserver/HA IP
   DUCK_VOLUME="50%"                   # music volume when ducked
   LED_BRIGHTNESS="31"                 # LED brightness 1-31
   WAKE_WORD="ok_nabu"                 # wake word model name
   ```
3. Run it:
   ```bash
   bash setup.sh
   ```
4. When done, add the satellite to Home Assistant:
   **Settings → Devices & Services → Add Integration → Wyoming Protocol**
   Use your Pi's IP and port `10700`.

The script handles everything: HAT driver, Wyoming Satellite, openWakeWord, Snapclient, LEDs, chimes, PulseAudio, and all services.

> **Note on the reboot:** If the ReSpeaker driver isn't installed yet, the script will install it and exit asking you to reboot. After rebooting, just run `bash setup.sh` again — it will detect the driver is active and continue from where it left off.

---

## Manual Setup

### Prerequisites

- Raspberry Pi OS (Bookworm or newer)
- ReSpeaker 2-Mic HAT v2 physically mounted on the Pi

### 1. Install ReSpeaker HAT driver

The HAT requires a device tree overlay to be compiled and installed.
**A reboot is required after this step.**

```bash
sudo apt-get install git make device-tree-compiler

git clone --depth=1 https://github.com/Seeed-Studio/seeed-linux-dtoverlays.git
cd seeed-linux-dtoverlays
make overlays/rpi/respeaker-2mic-v2_0-overlay.dtbo
sudo cp overlays/rpi/respeaker-2mic-v2_0-overlay.dtbo /boot/firmware/overlays/respeaker-2mic-v2_0.dtbo
echo "dtoverlay=respeaker-2mic-v2_0" | sudo tee -a /boot/firmware/config.txt

sudo reboot
```

After rebooting, verify the HAT is detected:
```bash
arecord -l   # should list seeed2micvoicec
aplay -l     # should list seeed2micvoicec
```

### 2. Install system packages

```bash
sudo apt-get install git python3-venv python3-spidev python3-gpiozero pulseaudio snapclient alsa-utils
```

### 3. Install Wyoming Satellite

```bash
git clone https://github.com/rhasspy/wyoming-satellite.git ~/wyoming-satellite
cd ~/wyoming-satellite
python3 -m venv .venv
.venv/bin/pip3 install --upgrade pip wheel setuptools
.venv/bin/pip3 install -e .
```

### 4. Install wyoming-openwakeword

```bash
git clone https://github.com/rhasspy/wyoming-openwakeword.git ~/wyoming-openwakeword
cd ~/wyoming-openwakeword
python3 -m venv .venv
.venv/bin/pip3 install --upgrade pip wheel setuptools
.venv/bin/pip3 install -e .
```

### 5. Set up Python venv for LED service

```bash
cd ~/wyoming-satellite/examples
python3 -m venv --system-site-packages .venv
.venv/bin/pip3 install --upgrade pip wheel setuptools
.venv/bin/pip3 install 'wyoming==1.5.2'
```

### 6. Deploy 2mic_service.py

Copy the `2mic_service.py` from this repo into `~/wyoming-satellite/examples/`.
This is a modified version of the original that adds:
- Mute button support on GPIO 17
- Red pulsing LEDs while muted
- Night mode (LEDs off between 20:00–07:00)
- RGB cycle effect during transcript processing
- Yellow blink on pipeline completion

### 7. Download wake/done sound files

```bash
mkdir -p ~/wyoming-satellite/sounds
wget -q -O ~/wyoming-satellite/sounds/awake.wav https://raw.githubusercontent.com/rhasspy/wyoming-satellite/master/sounds/awake.wav
wget -q -O ~/wyoming-satellite/sounds/done.wav https://raw.githubusercontent.com/rhasspy/wyoming-satellite/master/sounds/done.wav
```

### 8. Create the LED systemd service

```bash
sudo systemctl edit --force --full 2mic_leds.service
```

```ini
[Unit]
Description=2Mic LEDs

[Service]
Type=simple
ExecStart=/home/your_username/wyoming-satellite/examples/.venv/bin/python3 2mic_service.py --uri 'tcp://127.0.0.1:10500'
WorkingDirectory=/home/your_username/wyoming-satellite/examples
Restart=always
RestartSec=1

[Install]
WantedBy=default.target
```

### 9. Configure PulseAudio in system mode

Create the service:
```bash
sudo systemctl edit --force --full pulseaudio.service
```

```ini
[Unit]
Description=PulseAudio System-Wide Daemon
After=sound.target

[Service]
Type=notify
ExecStart=/usr/bin/pulseaudio --system --realtime --disallow-exit --no-cpu-limit
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

Set the ReSpeaker as default sink/source:
```bash
sudo mkdir -p /etc/pulse/system.pa.d
sudo nano /etc/pulse/system.pa.d/seeed2mic.pa
```

```
set-default-sink alsa_output.platform-soc_sound.stereo-fallback
set-default-source alsa_input.platform-soc_sound.stereo-fallback
```

Add users to the `pulse-access` group:
```bash
sudo adduser your_username pulse-access
sudo adduser _snapclient pulse-access
```

> **Note:** The sink/source names (`alsa_output.platform-soc_sound.*`) are set
> via `module-default-device-restore` at runtime. After first boot, run:
> ```bash
> PULSE_SERVER=unix:/run/pulse/native pactl set-default-sink alsa_output.platform-soc_sound.stereo-fallback
> PULSE_SERVER=unix:/run/pulse/native pactl set-default-source alsa_input.platform-soc_sound.stereo-fallback
> ```

### 10. Create audio ducking scripts

```bash
nano ~/wyoming-satellite/duck.sh
```

```bash
#!/bin/bash
export PULSE_SERVER=unix:/run/pulse/native
for i in $(pactl list sink-inputs short | awk '{print $1}'); do
    if pactl list sink-inputs | grep -A 35 "Sink Input #$i" | grep -q "snapclient"; then
        pactl set-sink-input-volume "$i" 50%
    fi
done
```

```bash
nano ~/wyoming-satellite/unduck.sh
```

```bash
#!/bin/bash
export PULSE_SERVER=unix:/run/pulse/native
for i in $(pactl list sink-inputs short | awk '{print $1}'); do
    if pactl list sink-inputs | grep -A 35 "Sink Input #$i" | grep -q "snapclient"; then
        pactl set-sink-input-volume "$i" 100%
    fi
done
```

```bash
chmod +x ~/wyoming-satellite/duck.sh ~/wyoming-satellite/unduck.sh
```

### 11. Configure Snapclient

```bash
sudo nano /etc/default/snapclient
```

```
SNAPCLIENT_OPTS="--host 192.168.x.x --player pulse --sampleformat 44100:16:*"
PULSE_SERVER=unix:/run/pulse/native
```

Add a service override:
```bash
sudo systemctl edit snapclient.service
```

```ini
[Service]
SupplementaryGroups=pulse-access
```

### 12. Create openWakeWord service

```bash
sudo systemctl edit --force --full wyoming-openwakeword.service
```

```ini
[Unit]
Description=Wyoming openWakeWord
After=network.target

[Service]
Type=simple
User=your_username
WorkingDirectory=/home/your_username/wyoming-openwakeword
ExecStart=/home/your_username/wyoming-openwakeword/.venv/bin/python3 -m wyoming_openwakeword \
  --uri tcp://127.0.0.1:10400 \
  --preload-model "ok_nabu"
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
```

### 13. Create Wyoming Satellite service

```bash
sudo systemctl edit --force --full wyoming-satellite.service
```

```ini
[Unit]
Description=Wyoming Satellite
After=network.target wyoming-openwakeword.service
Requires=2mic_leds.service wyoming-openwakeword.service

[Service]
Type=simple
User=your_username
WorkingDirectory=/home/your_username/wyoming-satellite
Environment=PULSE_SERVER=unix:/run/pulse/native
ExecStart=/home/your_username/wyoming-satellite/.venv/bin/python3 -m wyoming_satellite \
  --name "RPI Voice Satellite" \
  --uri tcp://0.0.0.0:10700 \
  --mic-command "arecord -D pulse -r 16000 -c 1 -f S16_LE -t raw" \
  --snd-command "aplay -D pulse -r 22050 -c 1 -f S16_LE -t raw" \
  --wake-uri tcp://127.0.0.1:10400 \
  --wake-word-name "ok_nabu" \
  --awake-wav "/home/your_username/wyoming-satellite/sounds/awake.wav" \
  --done-wav "/home/your_username/wyoming-satellite/sounds/done.wav" \
  --event-uri tcp://127.0.0.1:10500 \
  --detection-command "/home/your_username/wyoming-satellite/duck.sh" \
  --tts-played-command "/home/your_username/wyoming-satellite/unduck.sh"
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
```

### 14. Enable and start everything

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now pulseaudio.service 2mic_leds.service wyoming-openwakeword.service
sudo systemctl enable wyoming-satellite.service snapclient.service
sudo systemctl restart wyoming-satellite.service snapclient.service
```

---

## Services Overview

| Service | Port | Description |
|---|---|---|
| `wyoming-satellite` | 10700 | Main satellite process |
| `wyoming-openwakeword` | 10400 | Local wake word detection |
| `2mic_leds` | 10500 | LED control + mute button |
| `pulseaudio` | — | System-wide audio daemon |
| `snapclient` | — | Snapcast music client |

---

## Troubleshooting

**LEDs not working**
- Check SPI is enabled: `ls /dev/spidev*` should show `/dev/spidev0.1`
- Check service: `sudo systemctl status 2mic_leds.service`

**Wake word not detected**
- Check openwakeword: `sudo systemctl status wyoming-openwakeword.service`
- Check logs: `journalctl -u wyoming-openwakeword.service --since "5 min ago"`
- Verify satellite has `--wake-uri`: `grep wake-uri /etc/systemd/system/wyoming-satellite.service`

**No microphone audio**
- Verify PulseAudio sees the ReSpeaker: `PULSE_SERVER=unix:/run/pulse/native pactl list sources short`
- Check the source name contains `soc_sound`

**No TTS audio / no Snapclient audio**
- Check the default sink: `PULSE_SERVER=unix:/run/pulse/native pactl info | grep "Default Sink"`
- If wrong, set it manually: `PULSE_SERVER=unix:/run/pulse/native pactl set-default-sink alsa_output.platform-soc_sound.stereo-fallback`

**Ducking not working**
- Test manually: `bash ~/wyoming-satellite/duck.sh`
- Check sink input count: `PULSE_SERVER=unix:/run/pulse/native pactl list sink-inputs short`

**No chime sounds**
- Verify files exist: `ls ~/wyoming-satellite/sounds/`
- Test playback: `PULSE_SERVER=unix:/run/pulse/native aplay ~/wyoming-satellite/sounds/awake.wav`
