#!/bin/sh
# 输出仓库内所有需要 ShellCheck 的 shell 文件（每行一个），供 CI 与本地复用。
# 包含：*.sh（排除 .git、work 构建目录）以及无扩展名但 shebang 为 sh/bash 的脚本。
# 排除：Python 等其他解释器脚本、udev 规则、内核配置文件。
set -eu

cd "$(dirname "$0")/.."

# 1) 所有 .sh 文件
find . -name '*.sh' -type f \
  -not -path './.git/*' \
  -not -path './work/*'

# 2) 无扩展名、shebang 指向 sh/bash 的可执行脚本
find guest -type f -not -name '*.*' -not -path '*/rules.d/*' |
while IFS= read -r f; do
    shebang=$(head -n 1 "$f" 2>/dev/null || true)
    case "$shebang" in
        *'/bin/sh'*|*'/bin/bash'*|*'env bash'*)
            echo "$f"
            ;;
    esac
done
