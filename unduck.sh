#!/bin/bash
export PULSE_SERVER=unix:/run/pulse/native
for i in $(pactl list sink-inputs short | awk '{print $1}'); do
    if pactl list sink-inputs | grep -A 35 "Sink Input #$i" | grep -q "snapclient"; then
        pactl set-sink-input-volume "$i" 100%
    fi
done
