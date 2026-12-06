#!/usr/bin/env bash
set -euo pipefail

# Install `scope-ctx` CLI into ~/.local/bin and the `scope-browser` skill into
# local agent skill directories (~/.gemini/skills and ~/.claude/skills).

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DIR="${HOME}/.local/bin"
CLI_SRC="${ROOT}/scripts/scope-ctx"
SKILL_SRC="${ROOT}/skills/scope-browser"

mkdir -p "${BIN_DIR}"
ln -sfn "${CLI_SRC}" "${BIN_DIR}/scope-ctx"
echo "Installed CLI: ${BIN_DIR}/scope-ctx -> ${CLI_SRC}"

for agent_dir in "${HOME}/.gemini" "${HOME}/.claude"; do
    if [[ -d "${agent_dir}" ]]; then
        mkdir -p "${agent_dir}/skills"
        ln -sfn "${SKILL_SRC}" "${agent_dir}/skills/scope-browser"
        echo "Installed skill: ${agent_dir}/skills/scope-browser -> ${SKILL_SRC}"
    fi
done

if [[ ":${PATH}:" != *":${BIN_DIR}:"* ]]; then
    echo "Note: add ${BIN_DIR} to your PATH to invoke \`scope-ctx\` from anywhere."
fi
