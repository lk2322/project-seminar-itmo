-- Объединение алертов в один инцидент (FR-10).
-- Применяется после docs/design/schema.sql из ЛР 3.
BEGIN;

CREATE TABLE alert (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    incident_id  bigint REFERENCES incident (id),
    service_id   integer NOT NULL REFERENCES service (id),
    name         text NOT NULL,
    fingerprint  text NOT NULL,
    starts_at    timestamptz NOT NULL,
    received_at  timestamptz NOT NULL DEFAULT now(),
    UNIQUE (fingerprint, starts_at)
);
COMMENT ON TABLE alert IS 'Алерт. incident_id пуст, пока алерт не отнесён к инциденту (FR-10)';
CREATE INDEX ON alert (incident_id);
CREATE INDEX ON alert (received_at) WHERE incident_id IS NULL;

-- Уже сохранённые алерты переносятся в новую таблицу.
INSERT INTO alert (incident_id, service_id, name, fingerprint, starts_at, received_at)
SELECT id, symptom_service_id, 'не сохранено', alert_fingerprint, created_at, created_at
  FROM incident WHERE alert_fingerprint IS NOT NULL;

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

COMMIT;
