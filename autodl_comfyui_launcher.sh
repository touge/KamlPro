#!/usr/bin/env bash

# === 0. Resolve ComfyUI Working Directory ===
SOURCE="${BASH_SOURCE[0]}"
while [ -L "$SOURCE" ]; do
    DIR="$(cd -P "$(dirname "$SOURCE")" >/dev/null 2>&1 && pwd)"
    SOURCE="$(readlink "$SOURCE")"
    [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SOURCE")" >/dev/null 2>&1 && pwd)"

if [ -f "$SCRIPT_DIR/main.py" ]; then
    WORK_DIR="$SCRIPT_DIR"
elif [ -d "$HOME/aigc/ComfyUI" ] && [ -f "$HOME/aigc/ComfyUI/main.py" ]; then
    WORK_DIR="$HOME/aigc/ComfyUI"
else
    echo "[ERROR] Cannot find ComfyUI main.py!"
    exit 1
fi

cd "$WORK_DIR" || exit 1

# === 1. Parse Command-Line Arguments ===
PORT="6006"
IP="0.0.0.0"
EXTRA_ARGS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --port|-port|-p)
            if [[ -n "$2" && "$2" != -* ]]; then
                PORT="$2"
                shift 2
            else
                echo "[ERROR] $1 requires a port number."
                exit 1
            fi
            ;;
        --listen|-listen)
            if [[ -n "$2" && "$2" != -* ]]; then
                IP="$2"
                shift 2
            else
                IP="0.0.0.0"
                shift
            fi
            ;;
        *)
            EXTRA_ARGS+=("$1")
            shift
            ;;
    esac
done

# === 2. Activate Python 3.13 Conda Environment ===
ENV_DIR="$HOME/aigc/python3.13"
[ -d "$WORK_DIR/python3.13" ] && ENV_DIR="$WORK_DIR/python3.13"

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

if [ "$CONDA_AVAILABLE" = "true" ] && [ -d "$ENV_DIR" ]; then
    conda deactivate >/dev/null 2>&1 || true
    if conda activate "$ENV_DIR" >/dev/null 2>&1; then
        PYTHON_CMD="python"
    fi
fi

if [ -z "$PYTHON_CMD" ]; then
    if [ -x "$ENV_DIR/bin/python" ]; then
        PYTHON_CMD="$ENV_DIR/bin/python"
    else
        PYTHON_CMD="python"
    fi
fi

# === 3. Environment Info & Launch ===
echo "Working directory: $(pwd)"
echo "Python version:"
"$PYTHON_CMD" --version

echo "PyTorch version:"
"$PYTHON_CMD" -c "import importlib.util; spec = importlib.util.find_spec('torch'); print(__import__('torch').__version__ if spec else 'PyTorch not installed')"

FINAL_ARGS=(-s main.py --listen "$IP" --port "$PORT" --disable-auto-launch --use-pytorch-cross-attention --enable-manager --preview-method none "${EXTRA_ARGS[@]}")

echo "Final command:"
echo "$PYTHON_CMD ${FINAL_ARGS[*]}"
echo ""

exec "$PYTHON_CMD" "${FINAL_ARGS[@]}"