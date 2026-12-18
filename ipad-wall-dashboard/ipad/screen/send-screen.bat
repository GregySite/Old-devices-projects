@echo off
rem Sends this PC's screen to the iPad's "Screen" app (over Wi-Fi, same network as the iPad).
rem   send-screen.bat                 to dashboard.local
rem   send-screen.bat 192.168.1.20    to this address (the one shown by the iPad)
rem Requires ffmpeg: in a terminal, "winget install ffmpeg" (or https://www.gyan.dev/ffmpeg/builds/).
rem Ctrl-C to stop: the iPad goes back to the dashboard by itself.
setlocal
set IPAD=%~1
if "%IPAD%"=="" set IPAD=dashboard.local
if "%WIDTH%"=="" set WIDTH=1600
if "%BITRATE%"=="" set BITRATE=6M
if "%FPS%"=="" set FPS=30

where ffmpeg >nul 2>nul || (echo ffmpeg not found: install it with "winget install ffmpeg", then open a new terminal. & pause & exit /b 1)

echo Opening the Screen app on the iPad (%IPAD%)...
curl -s -m 8 -X POST -H "Content-Type: application/json" -d "{\"action\":\"screen\"}" http://%IPAD%:8080/api/action >nul || (echo iPad unreachable: check that it is on the same Wi-Fi, or give its address. & pause & exit /b 1)
timeout /t 4 /nobreak >nul

echo Sending the screen to the iPad... Ctrl-C to stop.
rem capture: gdigrab (every Windows); compression: fast x264, no B-frames, one key frame per second
ffmpeg -hide_banner -loglevel warning -stats -f gdigrab -framerate %FPS% -draw_mouse 1 -i desktop ^
  -vf "scale=%WIDTH%:-2" -pix_fmt yuv420p -c:v libx264 -preset ultrafast -tune zerolatency -bf 0 -g %FPS% ^
  -b:v %BITRATE% -maxrate %BITRATE% -bufsize 2M -f h264 tcp://%IPAD%:5000
endlocal
