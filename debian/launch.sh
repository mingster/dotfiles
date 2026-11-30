#!/bin/bash

# enable correct mouse cursor
xsetroot -cursor_name left_ptr &

# set desktop background
feh --bg-scale ~/dotfiles/wallpaper/wallpaper.png &

# start syncthing
syncthing -no-browser

# nm-applet
nm-applet &
