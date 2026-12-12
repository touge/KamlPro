#!/usr/bin/env bash

# === 0. Resolve Real Script Directory (Supports symlinks & execution from any path) ===
SOURCE="${BASH_SOURCE[0]}"
while [ -L "$SOURCE" ]; do
    DIR="$(cd -P "$(dirname "$SOURCE")" >/dev/null 2>&1 && pwd)"
    SOURCE="$(readlink "$SOURCE")"
    [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SOURCE")" >/dev/null 2>&1 && pwd)"

cd "$SCRIPT_DIR" || {
    echo "[ERROR] Failed to switch to script directory: $SCRIPT_DIR"
    exit 1
}

echo "=========================================================="
echo "  Kalm -- AI Gateway Controller Startup Script"
echo "=========================================================="
echo "[INFO] Current working directory: $(pwd)"
echo ""

# Initialize default parameters
PORT=""
HOST_ADDRESS=""
INSTALL_DEPS="false"
EXIT_CODE=0

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --port)
            if [[ -z "$2" || "$2" == --* ]]; then
                echo "[ERROR] --port requires a value."
                exit 1
            fi
            PORT="$2"
            shift 2
            ;;
        --host)
            if [[ -z "$2" || "$2" == --* ]]; then
                echo "[ERROR] --host requires a value."
                exit 1
            fi
            HOST_ADDRESS="$2"
            shift 2
            ;;
        --install-deps)
            INSTALL_DEPS="true"
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [--host <host>] [--port <port>] [--install-deps]"
            exit 0
            ;;
        *)
            echo "[ERROR] Unknown option: $1"
            echo ""
            echo "Usage: $0 [--host <host>] [--port <port>] [--install-deps]"
            exit 1
            ;;
    esac
done

# === 1. Python Environment Detection ===
PYTHON_CMD=""
ENV_DIR=""
CONDA_AVAILABLE="false"

# Load Conda hook for non-interactive subshells
if command -v conda >/dev/null 2>&1; then
    eval "$(conda shell.bash hook)" >/dev/null 2>&1 && CONDA_AVAILABLE="true"
else
    for CONDA_SH in \
        "$HOME/miniconda3/etc/profile.d/conda.sh" \
        "$HOME/anaconda3/etc/profile.d/conda.sh" \
        "/root/miniconda3/etc/profile.d/conda.sh" \
        "/opt/conda/etc/profile.d/conda.sh"; do
        if [ -f "$CONDA_SH" ]; then
            # shellcheck disable=SC1090
            source "$CONDA_SH" >/dev/null 2>&1 && CONDA_AVAILABLE="true"
            break
        fi
    done
fi

# Candidate environment directories (prioritizing ~/aigc/python3.11)
CANDIDATE_DIRS=(
    "$HOME/aigc/python3.11"
    "$SCRIPT_DIR/python3.11"
    "$SCRIPT_DIR/.venv"
    "$SCRIPT_DIR/venv"
)

for DIR in "${CANDIDATE_DIRS[@]}"; do
    if [ -d "$DIR" ]; then
        ENV_DIR="$DIR"
        break
    fi
done

if [ -n "$ENV_DIR" ]; then
    echo "[INFO] Detected environment directory: $ENV_DIR"
    if [ "$CONDA_AVAILABLE" = "true" ]; then
        echo "[INFO] Activating Conda virtual environment..."
        conda deactivate >/dev/null 2>&1 || true
        if conda activate "$ENV_DIR" >/dev/null 2>&1; then
            echo "[SUCCESS] Conda environment activated successfully."
            PYTHON_CMD="python"
        else
            echo "[WARNING] Conda activation failed. Trying direct python executable..."
        fi
    fi

    if [ -z "$PYTHON_CMD" ] && [ -x "$ENV_DIR/bin/python" ]; then
        PYTHON_CMD="$ENV_DIR/bin/python"
    fi
fi

# Fallback to named conda environment 'kalm'
if [ -z "$PYTHON_CMD" ] && [ "$CONDA_AVAILABLE" = "true" ]; then
    echo "[INFO] Trying to activate Conda named environment 'kalm'..."
    conda deactivate >/dev/null 2>&1 || true
    if conda activate kalm >/dev/null 2>&1; then
        echo "[SUCCESS] Conda environment 'kalm' activated successfully."
        PYTHON_CMD="python"
    fi
fi

# Fallback to system default python3 / python
if [ -z "$PYTHON_CMD" ]; then
    if command -v python3 >/dev/null 2>&1; then
        echo "[INFO] No local environment found. Using system default python3."
        PYTHON_CMD="python3"
    elif command -v python >/dev/null 2>&1; then
        echo "[INFO] No local environment found. Using system default python."
        PYTHON_CMD="python"
    fi
fi

if [ -z "$PYTHON_CMD" ]; then
    echo "[ERROR] No usable Python environment found!"
    echo "Please ensure Python is installed or create ~/aigc/python3.11."
    exit 1
fi

echo "[INFO] Python Interpreter: $PYTHON_CMD"
echo "[INFO] $($PYTHON_CMD --version 2>&1)"
echo ""

# === 2. Dependency Check and Installation ===
NEED_INSTALL_DEPS="false"
if ! "$PYTHON_CMD" -c "import uvicorn, fastapi, yaml" >/dev/null 2>&1; then
    NEED_INSTALL_DEPS="true"
fi

if [ "$NEED_INSTALL_DEPS" = "true" ]; then
    echo "[WARNING] Current Python environment is missing required packages [fastapi, uvicorn, yaml]..."
    if [ "$INSTALL_DEPS" != "true" ]; then
        read -r -p "Would you like to install dependencies from requirements.txt automatically? [y/n]: " CHOICE
        if [[ ! "$CHOICE" =~ ^[Yy]$ ]]; then
            echo "[ERROR] Missing required dependencies. Cannot start service."
            exit 1
        fi
    fi

    if [ ! -f "requirements.txt" ]; then
        echo "[WARNING] requirements.txt not found. Skipping dependency installation."
    else
        echo "[INFO] Installing dependencies, please wait..."
        if "$PYTHON_CMD" -m pip install -r requirements.txt -i https://pypi.tuna.tsinghua.edu.cn/simple; then
            echo "[SUCCESS] Dependencies installed successfully!"
        else
            echo "[ERROR] Failed to install dependencies. Please check your network or pip configuration."
            exit 1
        fi
    fi
fi

echo ""

# === 3. Service Start ===
echo "=========================================================="
echo "  Starting Kalm Main Service... (Press Ctrl+C to stop)"
echo "=========================================================="
echo ""

MAIN_ARGS=()
[ -n "$HOST_ADDRESS" ] && MAIN_ARGS+=(--host "$HOST_ADDRESS")
[ -n "$PORT" ] && MAIN_ARGS+=(--port "$PORT")

"$PYTHON_CMD" main.py "${MAIN_ARGS[@]}"
EXIT_CODE=$?

# === 4. Final Exit ===
echo ""
echo "=========================================================="
echo "  Kalm Service Stopped (Exit Code: $EXIT_CODE)"
echo "=========================================================="

exit $EXIT_CODE