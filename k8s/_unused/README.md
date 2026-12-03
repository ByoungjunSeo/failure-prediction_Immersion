# 미사용 리소스 보관

클러스터에 존재하지만 **어떤 워크로드도 참조하지 않는** 리소스를 기록용으로
내려받아 둔 곳입니다. 적용 대상이 아닙니다.

| 파일 | 리소스 | 확인 내용 |
|---|---|---|
| `serve-init-script.yaml` | `cm/serve-init-script` (`deploy_serve.sh`, 29행) | 2026-05-11 생성. 어떤 Deployment·CronJob·RayCluster 도 마운트하지 않음. 실제 Serve 재배포는 `cronjob/serve-deployer` 가 인라인 파이썬으로 수행 |

→ 삭제 여부는 운영자 판단입니다. 지우기 전에 이 파일에 내용이 남아 있는지
  확인하십시오.
