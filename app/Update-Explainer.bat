@echo off
rem Launches Windows Update Explainer from the folder distribution (visible console).
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Update-Explainer.ps1" %*
