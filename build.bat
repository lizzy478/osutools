@echo off
rem Rule: bin\ always holds the debug build with the test switches, dist\
rem only ever optimised builds without them (what players get).
rem
rem build.bat            debug build of all tools into bin\, osutools.exe with
rem                      the switches for automated screenshots
rem                      (-define:TEST_HOOKS=true)
rem build.bat test       the same (older name)
rem build.bat package    release zip for players: dist\osutools-<version>.zip
rem                      (osutools.exe, raylib.dll, license texts), no switches
rem build.bat release    the same as package
rem
rem The GUI uses raylib as a DLL: vendor:curl links the static C runtime and
rem the static raylib.lib wants the DLL one, which can't be mixed.
rem Only the GUI gets the program icon, so the command line tools are not
rem mistaken for the program to double-click.
rem Release builds keep only file names in panic messages, no local paths.
setlocal
cd /d "%~dp0"
for /f "delims=" %%i in ('odin root') do set ODINDIR=%%i
set GUI=-subsystem:windows -define:RAYLIB_SHARED=true -resource:res\osutools.rc
set FLAGS=-vet -strict-style -debug
set RELEASE=-vet -strict-style -o:speed -source-code-locations:filename
if /i "%1"=="package" goto package
if /i "%1"=="release" goto package

if not exist bin mkdir bin
odin build src\cli -out:bin\osuclean.exe %FLAGS% || exit /b 1
odin build src\gradescli -out:bin\osugrades.exe %FLAGS% || exit /b 1
odin build src\tools\dbinfo -out:bin\dbinfo.exe %FLAGS% || exit /b 1
odin build src\tools\scorecheck -out:bin\scorecheck.exe %FLAGS% || exit /b 1
odin build src\gui -out:bin\osutools.exe %FLAGS% %GUI% -define:TEST_HOOKS=true || exit /b 1
if not exist bin\raylib.dll copy /y "%ODINDIR%\vendor\raylib\windows\raylib.dll" bin\ >nul
exit /b 0

:package
rem version.odin: VERSION :: "0.9.0"  (third token, quotes stripped)
for /f "tokens=3" %%v in ('findstr /b "VERSION" src\version\version.odin') do set VER=%%~v
set OUT=dist\osutools-%VER%
if exist "%OUT%" rmdir /s /q "%OUT%"
mkdir "%OUT%\licenses" || exit /b 1
odin build src\gui -out:"%OUT%\osutools.exe" %RELEASE% %GUI% || exit /b 1
del /q "%OUT%\*.pdb" "%OUT%\*.exp" "%OUT%\*.lib" 2>nul
copy /y "%ODINDIR%\vendor\raylib\windows\raylib.dll" "%OUT%\" >nul || exit /b 1
copy /y LICENSE "%OUT%\LICENSE.txt" >nul
copy /y res\THIRD-PARTY.txt "%OUT%\licenses\" >nul
copy /y res\osu-LICENCE.txt "%OUT%\licenses\osu.txt" >nul
copy /y "%ODINDIR%\LICENSE" "%OUT%\licenses\odin.txt" >nul
copy /y "%ODINDIR%\vendor\raylib\LICENSE" "%OUT%\licenses\raylib.txt" >nul
copy /y "%ODINDIR%\vendor\curl\LICENSE" "%OUT%\licenses\curl.txt" >nul
copy /y "%ODINDIR%\vendor\curl\LICENSE.zlib.txt" "%OUT%\licenses\zlib.txt" >nul
copy /y "%ODINDIR%\vendor\curl\LICENSE.zstd.txt" "%OUT%\licenses\zstd.txt" >nul
copy /y "%ODINDIR%\vendor\curl\LICENSE.brotli.txt" "%OUT%\licenses\brotli.txt" >nul
copy /y "%ODINDIR%\vendor\curl\LICENSE.nghttp2.txt" "%OUT%\licenses\nghttp2.txt" >nul
if exist "%OUT%.zip" del /q "%OUT%.zip"
powershell -NoProfile -Command "Compress-Archive -Path '%OUT%\*' -DestinationPath '%OUT%.zip'" || exit /b 1
echo %OUT%.zip
exit /b 0
