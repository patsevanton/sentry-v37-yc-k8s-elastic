# Шаблоны дашбордов

Файлы:

- `sentry-issues-events-overview.json` — дашборд «Sentry Issues & Events Overview» (`uid: sentry-overview`) на метриках Prometheus exporter Sentry. Источник данных — переменная `DS_PROMETHEUS` (templating-переменная типа `datasource`, плагин `prometheus`).
- `sentry-issues-events-via-datasource.json` — дашборд «Sentry Issues & Events via grafana-sentry-datasource» (`uid: sentry-issues-events-via-datasource`) на плагине `grafana-sentry-datasource`. Источник данных — переменная `DS_SENTRY` (templating-переменная типа `datasource`, плагин `grafana-sentry-datasource`).

## Почему шаблоны переносимые

- Не зависят от фиксированного UID datasource: панели ссылаются на переменные
  `DS_PROMETHEUS` и `DS_SENTRY`, которые Grafana подставляет при импорте.
- В обоих JSON `id` равен `null`, а `uid` задан явно (`sentry-overview` и
  `sentry-issues-events-via-datasource`) — при импорте в другую систему с тем
  же `uid` дашборд обновится, а не продублируется.
- Блока `__inputs` (входов Grafana) в JSON нет: `${DS_PROMETHEUS}` и
  `${DS_SENTRY}` — обычные templating-переменные типа `datasource`, а не
  `__inputs`. API импорта с `inputs` для них не нужен.
- Переменные `project`, `environment`, `release` по умолчанию выставлены в
  `All` с `allValue: ".*"` (у дашборда на плагине — `allValue: ""`), поэтому
  панели не пустые при первом открытии.

## Импорт

1. Откройте Grafana: `Dashboards` -> `New` -> `Import`.
2. Загрузите нужный JSON из каталога `dashboard/`.
3. Вверху дашборда выберите datasource в переменной `DS_PROMETHEUS`
   (Prometheus/VictoriaMetrics) или `DS_SENTRY` (`grafana-sentry-datasource`).
   Для дашборда на плагине плагин должен быть установлен в Grafana.
4. Сохраните дашборд.

При импорте через API (`POST /api/dashboards/import`) блок `inputs` не нужен:
дашборд создаётся как есть, после чего выбранный datasource задаётся в
templating-переменной `DS_PROMETHEUS` / `DS_SENTRY`.
