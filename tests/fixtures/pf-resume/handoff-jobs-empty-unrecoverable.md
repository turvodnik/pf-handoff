---
status: active
session_id: fixture-jobs-empty-unrecoverable
task: T-999
updated: 2026-09-19 16:00
---

# HANDOFF: fixture — deferred, jobs: [] и в реестре нет строк «отложено до …»

## Цель
Fixture for pf-resume-deferred.sh (T-140): `deferred.jobs: []` with no matching «отложено до <after_human>» rows in the registry table — recovery fails, resume must ask the human instead of guessing or crashing on an empty list.

## Состояние (сделано и чем доказано)
- Реестр этой фикстуры не содержит таблицы заданий (симулирует утерю/обрезку реестра).

## Следующий шаг
Дождаться `/pf-resume`: `jobs: []`, восстановить нечем → спросить человека и остановиться.

## Блокеры и вопросы
нет

## Ключевые файлы и решения
- Решение: тестовая фикстура, не настоящий прогон.

## Не делать
- нет

## Реестр
session_id: fixture-jobs-empty-unrecoverable
Параметры: fix_rounds=3, parallel=2, batch=1. (таблица заданий отсутствует — реестр обрезан)

deferred: {after: 1789828620, after_human: "Сб 01:00", jobs: [], approved: true, asked_at: "2026-09-19 15:37", answer: "сейчас+после сброса"}
