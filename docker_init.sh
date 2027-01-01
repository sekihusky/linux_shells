#!/bin/bash

# 清空目前連線的 Docker daemon，保留 Docker 安裝與主機檔案。
set -Eeuo pipefail

case "$#:${1:-}" in
  1:-h|1:--help)
    echo '用法：bash docker_init.sh [--yes]'
    echo '清除所有容器、映像檔、volume、自訂網路與建置快取。--yes 略過確認。'
    exit 0
    ;;
  0:|1:--yes) ;;
  *) echo '用法：bash docker_init.sh [--yes]' >&2; exit 2 ;;
esac

context=$(docker context show)
echo "Docker context：$context"
docker info --format '主機：{{.Name}}（{{.ID}}）'
echo '將強制移除所有容器，包括執行中的容器，並清除映像檔、volume、自訂網路與建置快取。'
echo '容器和 volume 中的資料將永久刪除，請先確認備份。'

if [[ ${1:-} != --yes ]]; then
  if ! read -r -p '確認清空此 Docker 主機？請輸入 DELETE：' answer || [[ $answer != DELETE ]]; then
    echo '已取消清理。'
    exit 1
  fi
fi

# 先取得完整清單，查詢失敗時停止，空清單則略過。
remove_all() {
  local resource=$1
  shift
  local ids
  ids=$(docker "$resource" ls -q "$@")
  if [[ -n $ids ]]; then
    # 同一映像檔可能有多個標籤，僅刪除一次。
    printf '%s\n' "$ids" | sort -u | xargs -r docker "$resource" rm -f
  fi
}

trap 'echo "清理失敗，部分資源可能已刪除。請檢查上方錯誤訊息。" >&2' ERR
remove_all container -a
remove_all image -a --no-trunc
remove_all volume
docker network prune -f
docker builder prune -a -f

echo '========== CONTAINERS =========='
docker ps -a
echo '========== IMAGES =========='
docker images -a
echo '========== VOLUMES =========='
docker volume ls
echo '========== NETWORKS =========='
docker network ls
echo '========== DOCKER VERSION =========='
docker version

# prune 會略過仍在使用的網路，並保留 Docker 預設網路。
remaining=$(docker container ls -aq)
remaining+=$(docker image ls -aq)
remaining+=$(docker volume ls -q)
remaining+=$(docker network ls -q --filter type=custom)
if [[ -n $remaining ]]; then
  echo '仍有容器、映像檔、volume 或自訂網路，請檢查上方清單。' >&2
  exit 1
fi
echo 'Docker 資源清理完成。'\n
