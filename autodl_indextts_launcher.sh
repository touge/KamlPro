#!/usr/bin/env bash

# === 0. Resolve IndexTTS-API Working Directory ===
SOURCE="${BASH_SOURCE[0]}"
while [ -L "$SOURCE" ]; do
    DIR="$(cd -P "$(dirname "$SOURCE")" >/dev/null 2>&1 && pwd)"
    SOURCE="$(readlink "$SOURCE")"
    [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SOURCE")" >/dev/null 2>&1 && pwd)"

if [ -f "$SCRIPT_DIR/main.py" ]; then
    WORK_DIR="$SCRIPT_DIR"
elif [ -d "$HOME/aigc/IndexTTS-API" ] && [ -f "$HOME/aigc/IndexTTS-API/main.py" ]; then
    WORK_DIR="$HOME/aigc/IndexTTS-API"
else
    echo "[Error] main.py not found in $SCRIPT_DIR or $HOME/aigc/IndexTTS-API"
    exit 1
fi

cd "$WORK_DIR" || exit 1

# === 1. Parse Command-Line Arguments ===
PORT="8001"
IP="0.0.0.0"
EXTRA_ARGS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --port|-port|-p)
            if [[ -n "$2" && "$2" != -* ]]; then
                PORT="$2"
                shift 2
            else
                echo "[Error] $1 requires a port number."
                exit 1
            fi
            ;;
        --listen|-listen|--host|-host|-ip)
            if [[ -n "$2" && "$2" != -* ]]; then
                IP="$2"
                shift 2
            else
                IP="0.0.0.0"
                shift
            fi
            ;;
        -*)
            EXTRA_ARGS+=("$1")
            shift
            ;;
        *)
            # Shortcut: if argument does not start with '-', treat as port
            PORT="$1"
            shift
            ;;
    esac
done

# === 2. Detect & Activate Python Environment ===
PYTHON_CMD=""
CONDA_AVAILABLE="false"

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
    "$WORK_DIR/.venv"
    "$WORK_DIR/python3.11"
)

for DIR in "${CANDIDATE_DIRS[@]}"; do
    if [ -d "$DIR" ]; then
        if [ "$CONDA_AVAILABLE" = "true" ]; then
            conda deactivate >/dev/null 2>&1 || true
            if conda activate "$DIR" >/dev/null 2>&1; then
                PYTHON_CMD="python"
                echo "[Environment] Activated Conda env: $DIR"
                break
            fi
        fi
        if [ -x "$DIR/bin/python" ]; then
            PYTHON_CMD="$DIR/bin/python"
            echo "[Environment] Found python executable: $PYTHON_CMD"
            break
        fi
    fi
done

if [ -z "$PYTHON_CMD" ]; then
    if command -v python3 >/dev/null 2>&1; then
        PYTHON_CMD="python3"
        echo "[Environment] Found system python3: $(command -v python3)"
    elif command -v python >/dev/null 2>&1; then
        PYTHON_CMD="python"
        echo "[Environment] Found system python: $(command -v python)"
    else
        echo "[Error] Python executable not found!"
        echo "Please ensure $HOME/aigc/python3.11 exists or Python is installed in PATH."
        exit 1
    fi
fi

# === 3. Launch Service ===
FINAL_ARGS=(main.py --host "$IP" --port "$PORT" "${EXTRA_ARGS[@]}")

echo "[Launcher] Starting IndexTTS-API on $IP:$PORT ..."
echo "[Command] $PYTHON_CMD ${FINAL_ARGS[*]}"
echo ""

exec "$PYTHON_CMD" "${FINAL_ARGS[@]}"