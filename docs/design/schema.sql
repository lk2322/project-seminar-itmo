-- Схема БД системы диагностики отказов (PostgreSQL 16).
-- Физическое воплощение ER-модели из docs/design/report.md, раздел 4.4.
-- Проверка: psql -v ON_ERROR_STOP=1 -f docs/design/schema.sql

BEGIN;

CREATE TYPE incident_source AS ENUM ('alert', 'manual', 'dataset');
CREATE TYPE run_status      AS ENUM ('queued', 'collecting', 'ranking', 'verifying',
                                     'done', 'undetermined', 'degraded', 'failed');
CREATE TYPE verdict         AS ENUM ('confirmed', 'rejected', 'unclear');
CREATE TYPE step_kind       AS ENUM ('llm', 'tool');
CREATE TYPE step_status     AS ENUM ('ok', 'rejected', 'error', 'timeout');
CREATE TYPE signal_kind     AS ENUM ('metric', 'log', 'trace');
CREATE TYPE user_role       AS ENUM ('oncall', 'researcher', 'admin');

-- Справочники ----------------------------------------------------------------

CREATE TABLE monitored_system (
    id    smallint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name  text NOT NULL UNIQUE,
    kind  text NOT NULL CHECK (kind IN ('stand', 'benchmark', 'production'))
);
COMMENT ON TABLE monitored_system IS 'Наблюдаемое приложение: стенд, бенчмарк или промышленная система';

CREATE TABLE service (
    id         integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    system_id  smallint NOT NULL REFERENCES monitored_system (id),
    name       text NOT NULL,
    UNIQUE (system_id, name)
);
COMMENT ON TABLE service IS 'Микросервис наблюдаемого приложения';

CREATE TABLE fault_type (
    id        smallint PRIMARY KEY,
    code      text NOT NULL UNIQUE,
    title     text NOT NULL,
    category  text NOT NULL CHECK (category IN ('resource', 'network', 'code'))
);
COMMENT ON TABLE fault_type IS 'Тип отказа по классификации RCAEval: ресурсные, сетевые, ошибки в коде';

CREATE TABLE app_user (
    id          integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    login       text NOT NULL UNIQUE,
    role        user_role NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE app_user IS 'Пользователь, роль берётся из OIDC-провайдера (NFR-07)';

CREATE TABLE model_config (
    id              integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    model_name      text NOT NULL,
    model_digest    text NOT NULL,
    temperature     numeric(3, 2) NOT NULL DEFAULT 0,
    seed            integer,
    max_steps       smallint NOT NULL DEFAULT 20 CHECK (max_steps > 0),
    time_limit_s    smallint NOT NULL DEFAULT 240 CHECK (time_limit_s > 0),
    token_budget    integer NOT NULL CHECK (token_budget > 0),
    prompt_version  text NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    UNIQUE (model_name, model_digest, temperature, seed, max_steps,
            time_limit_s, token_budget, prompt_version)
);
COMMENT ON TABLE model_config IS 'Неизменяемая конфигурация модели и агента, фиксируется для каждого сеанса (NFR-10)';

-- Эталонные данные и эксперименты -------------------------------------------

CREATE TABLE dataset_case (
    id                  integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    dataset             text NOT NULL,
    dataset_version     text NOT NULL,
    case_ref            text NOT NULL,
    true_service_id     integer NOT NULL REFERENCES service (id),
    true_fault_type_id  smallint REFERENCES fault_type (id),
    true_path           jsonb,
    UNIQUE (dataset, dataset_version, case_ref)
);
COMMENT ON TABLE dataset_case IS 'Размеченный случай из RCAEval, OpenRCA, OpenRCA 2.0 или собственного стенда';
COMMENT ON COLUMN dataset_case.true_path IS 'Эталонный путь распространения отказа (разметка OpenRCA 2.0)';

CREATE TABLE experiment (
    id               integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name             text NOT NULL,
    config_id        integer NOT NULL REFERENCES model_config (id),
    dataset          text NOT NULL,
    dataset_version  text NOT NULL,
    ablation         text[] NOT NULL DEFAULT '{}',
    started_by       integer NOT NULL REFERENCES app_user (id),
    started_at       timestamptz NOT NULL DEFAULT now(),
    finished_at      timestamptz,
    metrics          jsonb
);
COMMENT ON TABLE experiment IS 'Пакетный прогон на наборе данных (FR-09)';
COMMENT ON COLUMN experiment.ablation IS 'Отключённые компоненты, например {ranking} или {llm}';
COMMENT ON COLUMN experiment.metrics IS 'AC@1, AC@3, AC@5, Avg@5, точность типа, Path Reachability, Node F1, Edge F1, время';

-- Инциденты и сеансы диагностики ---------------------------------------------

CREATE TABLE incident (
    id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source              incident_source NOT NULL,
    symptom_service_id  integer NOT NULL REFERENCES service (id),
    alert_fingerprint   text,
    dataset_case_id     integer REFERENCES dataset_case (id),
    window_start        timestamptz NOT NULL,
    window_end          timestamptz NOT NULL,
    created_by          integer REFERENCES app_user (id),
    created_at          timestamptz NOT NULL DEFAULT now(),
    CHECK (window_end > window_start),
    CHECK (source <> 'alert'   OR alert_fingerprint IS NOT NULL),
    CHECK (source <> 'dataset' OR dataset_case_id IS NOT NULL),
    CHECK (source <> 'manual'  OR created_by IS NOT NULL)
);
COMMENT ON TABLE incident IS 'Инцидент: алерт, ручной запуск или случай из набора данных (FR-01)';

CREATE TABLE diagnosis_run (
    id                     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    incident_id            bigint NOT NULL REFERENCES incident (id),
    config_id              integer NOT NULL REFERENCES model_config (id),
    experiment_id          integer REFERENCES experiment (id),
    status                 run_status NOT NULL DEFAULT 'queued',
    root_cause_service_id  integer REFERENCES service (id),
    fault_type_id          smallint REFERENCES fault_type (id),
    degraded_reason        text,
    summary                text,
    started_at             timestamptz NOT NULL DEFAULT now(),
    finished_at            timestamptz,
    CHECK (status <> 'done'     OR root_cause_service_id IS NOT NULL),
    CHECK (status <> 'degraded' OR degraded_reason IS NOT NULL),
    CHECK (finished_at IS NULL OR finished_at >= started_at)
);
COMMENT ON TABLE diagnosis_run IS 'Сеанс диагностики. done: причина подтверждена; undetermined: выдан top-k; degraded: без LLM или без части источников (NFR-08)';

CREATE TABLE candidate (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id      bigint NOT NULL REFERENCES diagnosis_run (id),
    service_id  integer NOT NULL REFERENCES service (id),
    rank        smallint NOT NULL CHECK (rank > 0),
    score       real NOT NULL,
    method      text NOT NULL,
    UNIQUE (run_id, rank),
    UNIQUE (run_id, service_id)
);
COMMENT ON TABLE candidate IS 'Сервис-кандидат на первопричину после ранжирования по графу вызовов (FR-04)';

CREATE TABLE hypothesis (
    id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    candidate_id   bigint NOT NULL REFERENCES candidate (id),
    fault_type_id  smallint REFERENCES fault_type (id),
    statement      text NOT NULL,
    verdict        verdict,
    decided_at     timestamptz,
    CHECK ((verdict IS NULL) = (decided_at IS NULL))
);
COMMENT ON TABLE hypothesis IS 'Гипотеза агента о причине и её итог (FR-05)';

-- Журнал агента и доказательства ---------------------------------------------

CREATE TABLE agent_step (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id       bigint NOT NULL REFERENCES diagnosis_run (id),
    step_no      smallint NOT NULL,
    kind         step_kind NOT NULL,
    tool_name    text,
    arguments    jsonb,
    status       step_status NOT NULL,
    tokens_in    integer,
    tokens_out   integer,
    duration_ms  integer NOT NULL CHECK (duration_ms >= 0),
    result_ref   text,
    created_at   timestamptz NOT NULL DEFAULT now(),
    UNIQUE (run_id, step_no),
    CHECK (kind <> 'tool' OR tool_name IS NOT NULL),
    -- Список разрешённых инструментов (NFR-02). Отклонённая попытка
    -- вызвать что-то другое тоже пишется в журнал, но со статусом rejected.
    CHECK (kind <> 'tool' OR status = 'rejected' OR tool_name IN
           ('get_service_graph', 'get_metrics_summary', 'query_metrics',
            'search_logs', 'get_traces'))
);
COMMENT ON TABLE agent_step IS 'Каждый вызов LLM и инструмента в сеансе; только добавление (NFR-06)';
COMMENT ON COLUMN agent_step.tokens_in IS 'Размер промпта, сверяется с model_config.token_budget (NFR-05)';

CREATE TABLE evidence (
    id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    hypothesis_id  bigint NOT NULL REFERENCES hypothesis (id),
    step_id        bigint NOT NULL REFERENCES agent_step (id),
    signal         signal_kind NOT NULL,
    summary        text NOT NULL,
    supports       boolean NOT NULL
);
COMMENT ON TABLE evidence IS 'Доказательство: фрагмент телеметрии из конкретного вызова инструмента (FR-07)';

CREATE TABLE propagation_step (
    run_id           bigint NOT NULL REFERENCES diagnosis_run (id),
    order_no         smallint NOT NULL CHECK (order_no > 0),
    from_service_id  integer NOT NULL REFERENCES service (id),
    to_service_id    integer NOT NULL REFERENCES service (id),
    evidence_id      bigint REFERENCES evidence (id),
    PRIMARY KEY (run_id, order_no),
    CHECK (from_service_id <> to_service_id)
);
COMMENT ON TABLE propagation_step IS 'Ребро пути распространения отказа от первопричины к симптому (FR-06)';

-- Обратная связь и аудит -----------------------------------------------------

CREATE TABLE feedback (
    id                    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id                bigint NOT NULL REFERENCES diagnosis_run (id),
    user_id               integer NOT NULL REFERENCES app_user (id),
    is_correct            boolean NOT NULL,
    actual_service_id     integer REFERENCES service (id),
    actual_fault_type_id  smallint REFERENCES fault_type (id),
    comment               text,
    created_at            timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE feedback IS 'Отметка дежурного: вывод верен или фактическая причина (FR-08)';

CREATE TABLE audit_event (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id      integer REFERENCES app_user (id),
    action       text NOT NULL,
    object_type  text NOT NULL,
    object_id    bigint,
    details      jsonb,
    created_at   timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE audit_event IS 'Действия пользователей и системы: просмотр отчёта, отметка, смена настроек (NFR-06, NFR-07)';

CREATE INDEX ON diagnosis_run (incident_id);
CREATE INDEX ON candidate (run_id);
CREATE INDEX ON agent_step (run_id);
CREATE INDEX ON evidence (hypothesis_id);
CREATE INDEX ON audit_event (created_at);

-- Правила целостности, которые нельзя выразить CHECK --------------------------

-- Доказательство берётся только из успешного вызова инструмента в том же
-- сеансе, что и гипотеза: ссылка на выдуманный или чужой результат не пройдёт.
CREATE FUNCTION check_evidence_step() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    s agent_step%ROWTYPE;
    hyp_run bigint;
BEGIN
    SELECT * INTO s FROM agent_step WHERE id = NEW.step_id;
    SELECT c.run_id INTO hyp_run
      FROM hypothesis h JOIN candidate c ON c.id = h.candidate_id
     WHERE h.id = NEW.hypothesis_id;
    IF s.kind <> 'tool' OR s.status <> 'ok' THEN
        RAISE EXCEPTION 'evidence must reference a successful tool call (step %)', s.id;
    END IF;
    IF s.run_id <> hyp_run THEN
        RAISE EXCEPTION 'evidence step % belongs to another run', s.id;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER evidence_step_guard BEFORE INSERT OR UPDATE ON evidence
    FOR EACH ROW EXECUTE FUNCTION check_evidence_step();

-- Гипотеза становится подтверждённой, только если есть хотя бы одно
-- поддерживающее доказательство.
CREATE FUNCTION check_confirmed_hypothesis() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.verdict = 'confirmed' AND NOT EXISTS (
        SELECT 1 FROM evidence WHERE hypothesis_id = NEW.id AND supports) THEN
        RAISE EXCEPTION 'hypothesis % cannot be confirmed without supporting evidence', NEW.id;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER hypothesis_confirm_guard BEFORE UPDATE OF verdict ON hypothesis
    FOR EACH ROW EXECUTE FUNCTION check_confirmed_hypothesis();

-- Журналы только дополняются (NFR-06). Удаление старых записей по сроку
-- хранения выполняет отдельная роль обслуживания, а не приложение.
CREATE FUNCTION forbid_change() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% is append-only', TG_TABLE_NAME;
END $$;
CREATE TRIGGER agent_step_append_only BEFORE UPDATE OR DELETE ON agent_step
    FOR EACH ROW WHEN (current_user <> 'diag_retention') EXECUTE FUNCTION forbid_change();
CREATE TRIGGER audit_event_append_only BEFORE UPDATE OR DELETE ON audit_event
    FOR EACH ROW WHEN (current_user <> 'diag_retention') EXECUTE FUNCTION forbid_change();

-- Начальное заполнение справочника типов отказов (RCAEval).
INSERT INTO fault_type (id, code, title, category) VALUES
    (1,  'cpu',    'Перегрузка CPU',                       'resource'),
    (2,  'mem',    'Утечка памяти',                        'resource'),
    (3,  'disk',   'Нагрузка на диск',                     'resource'),
    (4,  'socket', 'Нагрузка на сокеты',                   'resource'),
    (5,  'delay',  'Сетевая задержка',                     'network'),
    (6,  'loss',   'Потеря пакетов',                       'network'),
    (7,  'f1',     'Неверные значения параметров',         'code'),
    (8,  'f2',     'Пропущенные параметры',                'code'),
    (9,  'f3',     'Пропущен вызов функции',               'code'),
    (10, 'f4',     'Неверное возвращаемое значение',       'code'),
    (11, 'f5',     'Нет обработчика исключения',           'code');

COMMIT;
