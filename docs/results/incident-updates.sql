-- Открытый инцидент, привязка алертов и версии отчёта (FR-10, FR-11).
-- Применяется после docs/design/schema.sql из ЛР 3.
BEGIN;

-- 1. Инцидент открыт, пока его не закроет дежурный.
CREATE TYPE incident_status AS ENUM ('open', 'closed');
ALTER TABLE incident
    ADD COLUMN status     incident_status NOT NULL DEFAULT 'open',
    ADD COLUMN closed_at  timestamptz,
    ADD COLUMN closed_by  integer REFERENCES app_user (id),
    ADD CHECK ((status = 'closed') = (closed_at IS NOT NULL)),
    ADD CHECK ((status = 'closed') = (closed_by IS NOT NULL));

-- 2. Много алертов на один инцидент.
CREATE TYPE alert_link AS ENUM ('first', 'llm', 'graph', 'manual');
CREATE TABLE alert (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    incident_id  bigint REFERENCES incident (id),
    service_id   integer NOT NULL REFERENCES service (id),
    name         text NOT NULL,
    fingerprint  text NOT NULL,
    starts_at    timestamptz NOT NULL,
    received_at  timestamptz NOT NULL DEFAULT now(),
    link_method  alert_link,
    link_reason  text,
    UNIQUE (fingerprint, starts_at),
    CHECK ((incident_id IS NULL) = (link_method IS NULL)),
    CHECK (link_method <> 'llm' OR link_reason IS NOT NULL)
);
COMMENT ON TABLE alert IS 'Алерт. incident_id пуст, пока алерт не привязан к инциденту (FR-10)';
CREATE INDEX ON alert (incident_id);
CREATE INDEX ON alert (received_at) WHERE incident_id IS NULL;

INSERT INTO alert (incident_id, service_id, name, fingerprint, starts_at, received_at, link_method)
SELECT id, symptom_service_id, 'не сохранено', alert_fingerprint, created_at, created_at, 'first'
  FROM incident WHERE source = 'alert';

-- Вместе со столбцом удаляется и проверка, которая на него ссылалась.
ALTER TABLE incident DROP COLUMN alert_fingerprint;

-- Инцидент с источником alert должен иметь хотя бы один алерт.
-- Проверка выполняется в конце транзакции.
CREATE FUNCTION check_incident_alert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.source = 'alert' AND NOT EXISTS (
        SELECT 1 FROM alert WHERE incident_id = NEW.id)
    THEN
        RAISE EXCEPTION 'incident % has no alerts', NEW.id;
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER incident_alert_guard
    AFTER INSERT OR UPDATE OF source ON incident
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION check_incident_alert();

-- Алерт привязывается только к открытому инциденту того же приложения.
CREATE FUNCTION check_alert_link() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.incident_id IS NOT NULL AND NOT EXISTS (
        SELECT 1
          FROM incident i
          JOIN service si ON si.id = i.symptom_service_id
          JOIN service sa ON sa.id = NEW.service_id
         WHERE i.id = NEW.incident_id
           AND i.status = 'open'
           AND si.system_id = sa.system_id)
    THEN
        RAISE EXCEPTION 'incident % is closed or belongs to another system', NEW.incident_id;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER alert_link_guard BEFORE INSERT OR UPDATE OF incident_id ON alert
    FOR EACH ROW EXECUTE FUNCTION check_alert_link();

-- 3. Каждый сеанс уточнения создаёт новую версию отчёта
--    и ссылается на предыдущую версию того же инцидента.
ALTER TABLE diagnosis_run
    ADD COLUMN based_on_run_id  bigint UNIQUE,
    ADD COLUMN changes          text,
    ADD UNIQUE (id, incident_id),
    ADD FOREIGN KEY (based_on_run_id, incident_id) REFERENCES diagnosis_run (id, incident_id),
    ADD CHECK (based_on_run_id <> id),
    ADD CHECK (based_on_run_id IS NULL OR changes IS NOT NULL
               OR status NOT IN ('done', 'undetermined', 'degraded'));

-- 4. Затронутые сервисы в каждой версии отчёта.
CREATE TABLE affected_service (
    run_id       bigint NOT NULL REFERENCES diagnosis_run (id),
    service_id   integer NOT NULL REFERENCES service (id),
    basis        text NOT NULL CHECK (basis IN ('alert', 'path', 'anomaly')),
    description  text NOT NULL,
    PRIMARY KEY (run_id, service_id)
);

COMMIT;
