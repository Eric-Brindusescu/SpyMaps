@echo off
cd /d "%~dp0"

if not exist venv (
    echo Creating virtual environment...
    python -m venv venv
)

call venv\Scripts\activate

pip install -r requirements.txt --quiet

echo.
echo  Field Monitor backend starting on http://0.0.0.0:8000
echo  Dashboard : http://localhost:8000
echo  API docs  : http://localhost:8000/docs
echo.

uvicorn main:app --host 0.0.0.0 --port 8000 --reload
