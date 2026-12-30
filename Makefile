SHELL := /bin/sh
.DEFAULT_GOAL := help

export OFFLINE BUILD_PLATFORM EXPORT_PLATFORM

APISIX_IMAGE ?= apache/apisix:3.21.0-debian
MONGO_IMAGE ?= mongo:8.0
REDIS_IMAGE ?= redis:7.2

DATA_ARCHIVE ?= build/skynet-infra-data.tar.gz
INGRESS_ARCHIVE ?= build/skynet-infra-ingress.tar.gz
MONITORING_ARCHIVE ?= build/skynet-infra-monitoring.tar.gz

.NOTPARALLEL:
.PHONY: help check monitor-check deploy-check test-apisix-ctl test-ingress test-shared-dev \
	export-data export-ingress export-monitoring

help:
	@printf '%s\n' \
		"  make check              执行完整日常门禁（monitor-check + deploy-check + test-apisix-ctl）" \
		"  make monitor-check      离线校验监控栈全部配置、规则单测、看板与 run.sh 挂载归属" \
		"  make deploy-check       校验 6 份清单红线、INFRA_ROOT 挂载归属、文档链接与 dev init 状态机" \
		"  make test-apisix-ctl    执行 apisix-ctl.sh 纯离线单测（含仓外私钥路径守卫）" \
		"  make test-ingress       跨仓联调：真容器 APISIX + 游戏三节点端到端验收（需传入 SKYNET_GAME_DIR 与三节点镜像）" \
		"  make test-shared-dev    跨仓联调：共享开发双游戏三区隔离全链路验收（需传入 SKYNET_GAME_DIR）" \
		"  make export-data        导出数据组离线镜像包（mongo:8.0 + redis:7.2）" \
		"  make export-ingress     导出接入组离线镜像包（apache/apisix:3.21.0-debian）" \
		"  make export-monitoring  导出监控栈离线镜像包（monitoring/images.env 全部 5 个镜像）"

monitor-check:
	@sh monitoring/check.sh

deploy-check:
	@python3 -B tools/check_infra.py
	@sh tests/deploy_guard_test.sh

test-apisix-ctl:
	@sh tests/apisix_ctl_test.sh

check: monitor-check deploy-check test-apisix-ctl

# 联调前按联网/离线模式确保所需基础设施镜像就绪（OFFLINE=1 时绝不拉网，缺失直接报错）
define ENSURE_IMAGES_CMD
	sh -eu -c ' \
		ensure_img() { \
			img=$$1; \
			if docker image inspect "$$img" >/dev/null 2>&1; then return 0; fi; \
			if [ "$${OFFLINE:-0}" = "1" ] || [ "$${OFFLINE:-0}" = "true" ]; then \
				printf "缺少离线基础设施镜像：%s（请先执行对应 export-* 并导入）\n" "$$img" >&2; \
				exit 1; \
			fi; \
			if [ -n "$${BUILD_PLATFORM:-}" ]; then \
				docker pull --platform "$$BUILD_PLATFORM" "$$img"; \
			else \
				docker pull "$$img"; \
			fi; \
		}; \
		for img in "$$@"; do [ -n "$$img" ] && ensure_img "$$img"; done \
	' _
endef

test-ingress:
	@$(ENSURE_IMAGES_CMD) "$(APISIX_IMAGE)" "$(MONGO_IMAGE)" "$(REDIS_IMAGE)"
	@APISIX_IMAGE="$(APISIX_IMAGE)" MONGO_TEST_IMAGE="$(MONGO_IMAGE)" REDIS_TEST_IMAGE="$(REDIS_IMAGE)" \
		sh tests/ingress_smoke.sh

test-shared-dev:
	@sh -eu -c ' \
		. ./monitoring/images.env; \
		ensure_img() { \
			img=$$1; \
			if docker image inspect "$$img" >/dev/null 2>&1; then return 0; fi; \
			if [ "$${OFFLINE:-0}" = "1" ] || [ "$${OFFLINE:-0}" = "true" ]; then \
				printf "缺少离线基础设施镜像：%s（请先执行 export-data / export-ingress / export-monitoring 并导入）\n" "$$img" >&2; \
				exit 1; \
			fi; \
			if [ -n "$${BUILD_PLATFORM:-}" ]; then \
				docker pull --platform "$$BUILD_PLATFORM" "$$img"; \
			else \
				docker pull "$$img"; \
			fi; \
		}; \
		for img in "$(APISIX_IMAGE)" "$(MONGO_IMAGE)" "$(REDIS_IMAGE)" \
			"$$PROMETHEUS_IMAGE" "$$ALERTMANAGER_IMAGE" "$$ALLOY_IMAGE" "$$LOKI_IMAGE" "$$GRAFANA_IMAGE"; do \
			ensure_img "$$img"; \
		done \
	'
	@sh tests/shared_dev_e2e_test.sh

define EXPORT_IMAGES_CMD
	sh -eu -c ' \
		output=$$1; shift; \
		plat="$${EXPORT_PLATFORM:-}"; \
		for img in "$$@"; do \
			cur_plat=$$(docker image inspect --format "{{.Os}}/{{.Architecture}}" "$$img" 2>/dev/null || true); \
			if [ -z "$$cur_plat" ] || { [ -n "$$plat" ] && [ "$$cur_plat" != "$$plat" ]; }; then \
				if [ "$${OFFLINE:-0}" = "1" ] || [ "$${OFFLINE:-0}" = "true" ]; then \
					printf "缺少待导出的镜像：%s（平台=%s）\n" "$$img" "$${plat:-host}" >&2; \
					exit 1; \
				fi; \
				if [ -n "$$plat" ]; then docker pull --platform "$$plat" "$$img"; else docker pull "$$img"; fi; \
			fi; \
		done; \
		mkdir -p "$$(dirname "$$output")"; \
		tmp_out="$${output}.tmp.$$$$"; \
		trap '\''rm -f "$$tmp_out"'\'' EXIT INT TERM; \
		case "$$output" in \
			*.gz) docker save "$$@" | gzip -c > "$$tmp_out" ;; \
			*) docker save -o "$$tmp_out" "$$@" ;; \
		esac; \
		mv "$$tmp_out" "$$output"; \
		trap - EXIT INT TERM; \
		manifest="$${output}.manifest.txt"; \
		{ \
			printf "created_at=%s\n" "$$(date -u "+%Y-%m-%dT%H:%M:%SZ")"; \
			printf "export_platform=%s\n" "$${plat:-host}"; \
			for img in "$$@"; do \
				p=$$(docker image inspect --format "{{.Os}}/{{.Architecture}}" "$$img"); \
				id=$$(docker image inspect --format "{{.Id}}" "$$img"); \
				printf "image=%s platform=%s id=%s\n" "$$img" "$$p" "$$id"; \
			done; \
		} > "$$manifest"; \
		printf "已导出离线镜像包：%s\n清单文件：%s\n" "$$output" "$$manifest" \
	' _
endef

export-data:
	@$(EXPORT_IMAGES_CMD) "$(DATA_ARCHIVE)" "$(MONGO_IMAGE)" "$(REDIS_IMAGE)"

export-ingress:
	@$(EXPORT_IMAGES_CMD) "$(INGRESS_ARCHIVE)" "$(APISIX_IMAGE)"

export-monitoring:
	@sh -eu -c ' \
		. ./monitoring/images.env; \
		$(EXPORT_IMAGES_CMD) "$(MONITORING_ARCHIVE)" \
			"$$PROMETHEUS_IMAGE" "$$ALERTMANAGER_IMAGE" "$$ALLOY_IMAGE" "$$LOKI_IMAGE" "$$GRAFANA_IMAGE" \
	'
