-- BeyondFlow: Vorgangsverfolgung "Opportunity -> SAP-Auftrag -> zurueck an den Vertrieb" (ab 0.29)
-- Als ADMIN im SQL Worksheet mit F5 "Skript ausfuehren". Wiederholbar.
--
-- Je gewonnener Opportunity ein Vorgang mit Korrelations-ID und vier Zeitpunkten:
--   T0  Opportunity gewonnen, Korrelations-ID vergeben   (Hub, begin_track)
--   T1  CRM-Auftrag angelegt                             (S_ORDER zur Opportunity ueber S_EXT_REF/SFDC)
--   T2  SAP-Auftrag angelegt                             (S_ORDER.ERP_ORDER_NUM, Outbox "Verarbeitet")
--   T3  Salesforce kennt die SAP-Nummer                  (CX_BF_SYNC_STATE: Versand nach T2 mit aktuellem Stand)
-- Die Schritte werden aus diesen Daten abgeleitet (refresh in overdue), nicht nur aus Meldungen der Routen.
-- Soll-Zeiten je Schritt ab dem vorherigen Schritt; die Minuten uebergibt die Laufzeit (bf.track.sla.*).
SET DEFINE OFF

DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM all_tables WHERE owner = 'SIEBEL' AND table_name = 'CX_BF_TRACK';
  IF n = 0 THEN
    EXECUTE IMMEDIATE 'CREATE TABLE siebel.cx_bf_track (
      corr_id      VARCHAR2(40)   NOT NULL,
      opty_ext_id  VARCHAR2(30)   NOT NULL,
      label        VARCHAR2(200),
      order_id     VARCHAR2(15),
      order_num    VARCHAR2(30),
      sap_vbeln    VARCHAR2(20),
      t0           DATE           NOT NULL,
      t1           DATE,
      t2           DATE,
      t3           DATE,
      step         NUMBER(1)      DEFAULT 1 NOT NULL,
      due_dt       DATE,
      status_cd    VARCHAR2(30)   DEFAULT ''Laeuft'' NOT NULL,
      last_err     VARCHAR2(2000),
      last_err_dt  DATE,
      alarm_step   NUMBER(1),
      alarm_dt     DATE,
      inc_number   VARCHAR2(40),
      inc_sys_id   VARCHAR2(32),
      created      DATE           DEFAULT SYSDATE NOT NULL,
      last_upd     DATE           DEFAULT SYSDATE NOT NULL,
      CONSTRAINT cx_bf_track_p PRIMARY KEY (corr_id),
      CONSTRAINT cx_bf_track_u1 UNIQUE (opty_ext_id))';
    EXECUTE IMMEDIATE 'CREATE INDEX siebel.cx_bf_track_m1 ON siebel.cx_bf_track (step, due_dt)';
    EXECUTE IMMEDIATE 'CREATE INDEX siebel.cx_bf_track_m2 ON siebel.cx_bf_track (order_num)';
  END IF;
END;
/

-- ab 0.31: Incident Task, Ursache, automatische Wiederholung und Aufloesung
DECLARE
  PROCEDURE add_col(p_col VARCHAR2, p_def VARCHAR2) IS
    n NUMBER;
  BEGIN
    SELECT COUNT(*) INTO n FROM all_tab_columns WHERE owner = 'SIEBEL' AND table_name = 'CX_BF_TRACK' AND column_name = p_col;
    IF n = 0 THEN EXECUTE IMMEDIATE 'ALTER TABLE siebel.cx_bf_track ADD (' || p_col || ' ' || p_def || ')'; END IF;
  END;
BEGIN
  add_col('TASK_SYS_ID', 'VARCHAR2(32)');
  add_col('TASK_NUMBER', 'VARCHAR2(40)');
  add_col('ERR_CAUSE',   'VARCHAR2(2000)');
  add_col('FIX_DT',      'DATE');
  add_col('RES_DT',      'DATE');
END;
/

-- Erstfassung 0.29 hatte das Paket wie die Tabelle genannt; ein dabei entstandener Paketrumpf CX_BF_TRACK wird entfernt
DECLARE
  n NUMBER;
BEGIN
  SELECT COUNT(*) INTO n FROM all_objects WHERE owner = 'SIEBEL' AND object_name = 'CX_BF_TRACK' AND object_type = 'PACKAGE BODY';
  IF n > 0 THEN EXECUTE IMMEDIATE 'DROP PACKAGE BODY siebel.cx_bf_track'; END IF;
END;
/

CREATE OR REPLACE PACKAGE siebel.cx_bf_tracking AS
  -- Schritt 0: Vorgang zur Opportunity anlegen (oder vorhandenen liefern). p_won_at = Salesforce-Zeitstempel (ISO, UTC)
  PROCEDURE begin_track(p_opty IN VARCHAR2, p_label IN VARCHAR2, p_won_at IN VARCHAR2, o_corr OUT VARCHAR2);
  -- Schritt 1 sofort vermerken (sonst erkennt ihn overdue spaetestens beim naechsten Lauf)
  PROCEDURE link_order(p_corr IN VARCHAR2, p_order_num IN VARCHAR2, o_result OUT VARCHAR2);
  -- Korrelations-ID zu einer CRM-Auftragsnummer ('-' wenn keine)
  PROCEDURE corr_for_order(p_order_num IN VARCHAR2, o_corr OUT VARCHAR2);
  -- Letzte Fehlermeldung eines Vorgangs merken (ueber Korrelations-ID oder Auftragsnummer)
  PROCEDURE note(p_corr IN VARCHAR2, p_order_num IN VARCHAR2, p_msg IN VARCHAR2, o_result OUT VARCHAR2);
  -- Schritte aus den Daten ableiten; liefert ueberfaellige, fuer diesen Schritt noch nicht gemeldete Vorgaenge (JSON-Array, max. 20)
  -- Fachliche Pruefung wie cx_bf_sap.next_order: NULL = Auftrag ist fuer SAP vollstaendig
  FUNCTION data_err(p_order VARCHAR2) RETURN VARCHAR2 IS
    l_acc VARCHAR2(200); l_kunnr VARCHAR2(50); l_cfg NUMBER; l_items NUMBER := 0;
  BEGIN
    SELECT a.name, (SELECT MAX(e.ext_id) FROM siebel.s_ext_ref e
                     WHERE e.tbl_name = 'S_ORG_EXT' AND e.record_id = o.accnt_id AND e.ext_sys_cd = 'SAP_S4')
      INTO l_acc, l_kunnr
      FROM siebel.s_order o LEFT JOIN siebel.s_org_ext a ON a.row_id = o.accnt_id WHERE o.row_id = p_order;
    FOR r IN (SELECT prod_name, matnr FROM siebel.cx_sap_order_itm_v WHERE order_id = p_order ORDER BY ln_num) LOOP
      l_items := l_items + 1;
      IF r.matnr IS NULL THEN
        RETURN 'Produkt ''' || r.prod_name || ''' hat keine SAP-Materialnummer (Externe IDs, System SAP_S4)';
      END IF;
    END LOOP;
    IF l_kunnr IS NULL THEN
      RETURN 'Account ''' || l_acc || ''' hat keine SAP-Kundennummer (Externe IDs, System SAP_S4)';
    END IF;
    SELECT COUNT(*) INTO l_cfg FROM siebel.s_lst_of_val
     WHERE type = 'SAP_S4_CONFIG' AND name IN ('VKORG', 'VTWEG', 'SPART', 'AUART') AND val IS NOT NULL;
    IF l_cfg < 4 THEN RETURN 'SAP-Konfiguration unvollstaendig (Werteliste SAP_S4_CONFIG)'; END IF;
    IF l_items = 0 THEN RETURN 'Auftrag hat keine Positionen'; END IF;
    RETURN NULL;
  EXCEPTION WHEN NO_DATA_FOUND THEN RETURN 'Auftrag nicht gefunden';
  END data_err;

  -- Datenfehler, den ein Mitarbeiter beheben kann (danach wiederholt BeyondFlow selbst)
  FUNCTION is_data_err(p_err VARCHAR2) RETURN BOOLEAN IS
  BEGIN
    RETURN p_err LIKE '%(Externe IDs, System SAP_S4)%' OR p_err LIKE 'SAP-Konfiguration unvollstaendig%'
        OR p_err LIKE 'Auftrag hat keine Positionen%';
  END is_data_err;

  FUNCTION quoted(p VARCHAR2) RETURN VARCHAR2 IS
  BEGIN
    RETURN REGEXP_SUBSTR(p, '''([^'']+)''', 1, 1, NULL, 1);
  END quoted;

  -- Auftrag an den Mitarbeiter (Incident Task): Kurzbeschreibung
  FUNCTION task_short(p_err VARCHAR2) RETURN VARCHAR2 IS
  BEGIN
    RETURN SUBSTR(CASE
      WHEN p_err LIKE '%hat keine SAP-Kundennummer%' THEN 'SAP-Debitor fuer Account ''' || quoted(p_err) || ''' anlegen und im CRM hinterlegen'
      WHEN p_err LIKE '%hat keine SAP-Materialnummer%' THEN 'SAP-Material fuer Produkt ''' || quoted(p_err) || ''' im CRM hinterlegen'
      WHEN p_err LIKE 'Produktcode%gibt es im CRM nicht%' THEN 'Produkt ' || REGEXP_SUBSTR(p_err, 'Produktcode (\S+)', 1, 1, NULL, 1) || ' im CRM anlegen'
      WHEN p_err LIKE '%ist noch nicht im CRM%' THEN 'Account im CRM anlegen bzw. Abgleich Salesforce -> CRM pruefen'
      WHEN p_err LIKE 'SAP-Konfiguration%' THEN 'SAP-Vertriebsbereich im CRM pflegen (Werteliste SAP_S4_CONFIG)'
      ELSE 'Fehler im Auftragsablauf pruefen und beheben'
    END, 1, 160);
  END task_short;

  -- Auftrag an den Mitarbeiter (Incident Task): Beschreibung
  FUNCTION task_text(p_err VARCHAR2, p_label VARCHAR2, p_order VARCHAR2) RETURN VARCHAR2 IS
    l_todo VARCHAR2(2000);
  BEGIN
    l_todo := CASE
      WHEN p_err LIKE '%hat keine SAP-Kundennummer%' THEN
        '1. In SAP S/4HANA den Debitor fuer ''' || quoted(p_err) || ''' anlegen (oder den vorhandenen Debitor ermitteln).' || CHR(10)
        || '2. Im CRM beim Account unter Externe IDs die Kundennummer mit System SAP_S4 eintragen.'
      WHEN p_err LIKE '%hat keine SAP-Materialnummer%' THEN
        '1. In SAP S/4HANA die Materialnummer zu ''' || quoted(p_err) || ''' ermitteln (bzw. das Material anlegen).' || CHR(10)
        || '2. Im CRM beim Produkt unter Externe IDs die Materialnummer mit System SAP_S4 eintragen.'
      WHEN p_err LIKE 'Produktcode%gibt es im CRM nicht%' THEN
        'Im CRM das Produkt mit dieser Artikel-Nr. anlegen (oder in Salesforce den Produktcode korrigieren).'
      WHEN p_err LIKE '%ist noch nicht im CRM%' THEN
        'Pruefen, warum der Account nicht aus Salesforce ins CRM uebernommen wurde, und ihn anlegen.'
      WHEN p_err LIKE 'SAP-Konfiguration%' THEN
        'Im CRM die Werteliste SAP_S4_CONFIG (VKORG, VTWEG, SPART, AUART) vervollstaendigen.'
      ELSE 'Fehler analysieren und beheben.'
    END;
    RETURN SUBSTR('Fehler: ' || p_err || CHR(10)
      || 'Opportunity: ' || p_label || CHR(10)
      || 'CRM-Auftrag: ' || NVL(p_order, '-') || CHR(10) || CHR(10)
      || 'Bitte erledigen:' || CHR(10) || l_todo || CHR(10) || CHR(10)
      || 'Danach ist nichts weiter zu tun: BeyondFlow erkennt die Nachpflege innerhalb einer Minute, '
      || 'setzt den Auftrag automatisch fort, schliesst diesen Task und loest den Incident.', 1, 4000);
  END task_text;

  PROCEDURE overdue(p_sla1 IN VARCHAR2, p_sla2 IN VARCHAR2, p_sla3 IN VARCHAR2, o_json OUT VARCHAR2) IS
    a      json_array_t := json_array_t();
    o      json_object_t;
    l_sla1 NUMBER := NVL(TO_NUMBER(p_sla1), 15);
    l_sla2 NUMBER := NVL(TO_NUMBER(p_sla2), 30);
    l_sla3 NUMBER := NVL(TO_NUMBER(p_sla3), 10);
    l_ord  VARCHAR2(15); l_num VARCHAR2(30); l_created DATE; l_erp VARCHAR2(50);
    l_t1 DATE; l_t2 DATE; l_t3 DATE; l_step NUMBER; l_due DATE; l_msg VARCHAR2(2000); l_err VARCHAR2(2000);
    l_ob_status VARCHAR2(30); l_ob_err VARCHAR2(2000); l_ob_retry NUMBER; l_proc DATE;
    l_out DATE; l_hash VARCHAR2(64); l_known VARCHAR2(2000); l_fix DATE;
  BEGIN
    FOR r IN (SELECT * FROM siebel.cx_bf_track WHERE step < 4 ORDER BY t0 FOR UPDATE SKIP LOCKED) LOOP
      l_ord := r.order_id; l_num := r.order_num; l_erp := r.sap_vbeln;
      l_t1 := r.t1; l_t2 := r.t2; l_t3 := r.t3; l_fix := r.fix_dt;
      l_msg := NULL; l_err := NULL; l_known := NULL; l_proc := NULL; l_out := NULL; l_hash := NULL;
      l_ob_status := NULL; l_ob_err := NULL; l_ob_retry := NULL;

      -- T1: CRM-Auftrag zur Opportunity
      IF l_ord IS NULL THEN
        BEGIN
          SELECT o.row_id, o.order_num, o.created INTO l_ord, l_num, l_created
            FROM siebel.s_ext_ref e JOIN siebel.s_order o ON o.row_id = e.record_id
           WHERE e.tbl_name = 'S_ORDER' AND e.ext_sys_cd = 'SFDC' AND e.ext_id = r.opty_ext_id AND ROWNUM = 1;
          l_t1 := NVL(l_t1, GREATEST(l_created, r.t0));
          IF r.inc_sys_id IS NOT NULL THEN l_fix := NVL(l_fix, SYSDATE); END IF;
        EXCEPTION WHEN NO_DATA_FOUND THEN NULL;
        END;
      END IF;

      -- T2: SAP-Auftrag angelegt
      IF l_ord IS NOT NULL AND l_t2 IS NULL THEN
        SELECT MAX(erp_order_num) INTO l_erp FROM siebel.s_order WHERE row_id = l_ord;
        IF l_erp IS NOT NULL THEN
          SELECT MAX(processed_dt) INTO l_proc FROM siebel.s_int_outbox
           WHERE ext_sys_cd = 'SAP_S4' AND tbl_name = 'S_ORDER' AND record_id = l_ord AND status_cd = 'Verarbeitet';
          l_t2 := GREATEST(NVL(l_proc, SYSDATE), NVL(l_t1, r.t0));
          l_t1 := NVL(l_t1, l_t2);
        ELSE
          -- letzter Outbox-Eintrag zum Auftrag
          BEGIN
            SELECT status_cd, err_msg, NVL(retry_cnt, 0) INTO l_ob_status, l_ob_err, l_ob_retry FROM (
              SELECT status_cd, err_msg, retry_cnt FROM siebel.s_int_outbox
               WHERE ext_sys_cd = 'SAP_S4' AND tbl_name = 'S_ORDER' AND record_id = l_ord ORDER BY created DESC)
             WHERE ROWNUM = 1;
          EXCEPTION WHEN NO_DATA_FOUND THEN NULL;
          END;
          -- Selbstheilung: Datenfehler ist inzwischen behoben -> Auftrag erneut an SAP uebergeben
          IF l_ob_status = 'Fehler' AND is_data_err(l_ob_err) AND data_err(l_ord) IS NULL THEN
            BEGIN
              siebel.cx_sap_s4.submit_order(l_ord);
              l_fix := SYSDATE;
              l_ob_status := 'Neu'; l_ob_err := NULL;
            EXCEPTION WHEN OTHERS THEN NULL;
            END;
          END IF;
        END IF;
      END IF;

      -- T3: Salesforce hat den Stand mit SAP-Nummer erhalten
      IF l_t2 IS NOT NULL AND l_t3 IS NULL THEN
        BEGIN
          SELECT last_out_dt, crm_hash INTO l_out, l_hash FROM siebel.cx_bf_sync_state
           WHERE tbl_name = 'S_ORDER' AND row_id = l_ord AND ext_sys_cd = 'SFDC';
          IF l_out >= l_t2 AND l_hash = siebel.cx_bf_sfdc.order_hash(l_ord) THEN l_t3 := l_out; END IF;
        EXCEPTION WHEN NO_DATA_FOUND THEN NULL;
        END;
      END IF;

      l_step := CASE WHEN l_t1 IS NULL THEN 1 WHEN l_t2 IS NULL THEN 2 WHEN l_t3 IS NULL THEN 3 ELSE 4 END;
      l_due  := CASE l_step WHEN 1 THEN r.t0 + l_sla1 / 1440 WHEN 2 THEN l_t1 + l_sla2 / 1440 WHEN 3 THEN l_t2 + l_sla3 / 1440 END;

      -- bekannter (endgueltiger) Fehler im aktuellen Schritt -> sofort melden, nicht erst nach der Soll-Zeit
      IF l_step = 1 AND l_step = r.step THEN l_known := r.last_err; END IF;
      IF l_step = 2 AND l_ob_status = 'Fehler' THEN l_known := l_ob_err; END IF;

      UPDATE siebel.cx_bf_track
         SET order_id = l_ord, order_num = l_num, sap_vbeln = l_erp, t1 = l_t1, t2 = l_t2, t3 = l_t3,
             step = l_step, due_dt = l_due, fix_dt = l_fix,
             status_cd = CASE WHEN l_step = 4 THEN 'Abgeschlossen' WHEN l_known IS NOT NULL THEN 'Fehler'
                              WHEN SYSDATE > l_due THEN 'Ueberfaellig' ELSE 'Laeuft' END,
             last_err = CASE WHEN l_step <> r.step THEN NULL ELSE last_err END,
             last_upd = SYSDATE
       WHERE corr_id = r.corr_id;

      IF l_step < 4 AND (SYSDATE > l_due OR l_known IS NOT NULL) AND NVL(r.alarm_step, 0) <> l_step AND a.get_size < 20 THEN
        l_msg := CASE WHEN l_step = r.step THEN r.last_err END;
        l_err := NVL(l_known, l_msg);
        IF l_step = 2 THEN
          IF l_ob_status IS NOT NULL THEN
            l_msg := 'Outbox-Status ' || l_ob_status || ', Versuche ' || l_ob_retry
                     || CASE WHEN l_ob_err IS NOT NULL THEN ': ' || l_ob_err END;
            l_err := NVL(l_ob_err, l_err);
          ELSE
            l_msg := NVL(l_msg, 'Kein Outbox-Eintrag zum Auftrag ' || l_num || ' - Auftrag wurde nicht an SAP uebergeben');
          END IF;
        END IF;
        IF l_msg IS NULL THEN
          l_msg := CASE l_step
                     WHEN 1 THEN 'Zur Opportunity gibt es noch keinen CRM-Auftrag'
                     WHEN 3 THEN 'Salesforce-Opportunity hat die SAP-Nummer ' || l_erp || ' noch nicht erhalten'
                   END;
        END IF;
        IF l_err IS NOT NULL THEN
          UPDATE siebel.cx_bf_track SET err_cause = SUBSTR(l_err, 1, 2000) WHERE corr_id = r.corr_id;
        END IF;
        o := json_object_t();
        o.put('source', CASE WHEN l_known IS NOT NULL THEN 'fehler' ELSE 'soll-zeit' END);
        o.put('correlationId', r.corr_id);
        o.put('step', l_step);
        o.put('stepName', step_name(l_step));
        o.put('system', step_system(l_step));
        o.put('message', l_msg);
        -- konkreter Fehler (leer = Vorgang haengt ohne bekannte Ursache)
        o.put('error', l_err);
        o.put('label', r.label);
        o.put('oppId', r.opty_ext_id);
        o.put('orderNum', l_num);
        o.put('sapVbeln', l_erp);
        o.put('since', fmt(CASE l_step WHEN 1 THEN r.t0 WHEN 2 THEN l_t1 ELSE l_t2 END));
        o.put('due', fmt(l_due));
        o.put('slaMin', CASE l_step WHEN 1 THEN l_sla1 WHEN 2 THEN l_sla2 ELSE l_sla3 END);
        -- Auftrag an einen Mitarbeiter, wenn ein Fehler bekannt ist und es noch keinen Task gibt
        IF l_err IS NOT NULL AND r.task_sys_id IS NULL THEN
          o.put('taskShort', task_short(l_err));
          o.put('taskText', task_text(l_err, r.label, l_num));
        END IF;
        a.append(o);
      END IF;
    END LOOP;

    -- Vorgang mit Incident ist inzwischen abgeschlossen -> Task schliessen, Incident aufloesen
    FOR r IN (SELECT * FROM siebel.cx_bf_track
               WHERE step = 4 AND inc_sys_id IS NOT NULL AND res_dt IS NULL ORDER BY t0) LOOP
      EXIT WHEN a.get_size >= 20;
      o := json_object_t();
      o.put('source', 'geloest');
      o.put('correlationId', r.corr_id);
      o.put('label', r.label);
      o.put('incSysId', r.inc_sys_id);
      o.put('incNumber', r.inc_number);
      o.put('taskSysId', r.task_sys_id);
      o.put('taskNumber', r.task_number);
      o.put('cause', r.err_cause);
      o.put('orderNum', r.order_num);
      o.put('sapVbeln', r.sap_vbeln);
      o.put('fixed', fmt(r.fix_dt));
      o.put('t2', fmt(r.t2));
      o.put('t3', fmt(r.t3));
      a.append(o);
    END LOOP;
    COMMIT;
    o_json := a.to_string;
  END overdue;

  PROCEDURE incident_of(p_corr IN VARCHAR2, o_sys_id OUT VARCHAR2, o_number OUT VARCHAR2, o_label OUT VARCHAR2, o_opty OUT VARCHAR2);
  -- Incident merken; p_alarm_step > 0: dieser Schritt ist gemeldet (Soll-Zeit), 0: Meldung aus einer DLQ
  PROCEDURE set_incident(p_corr IN VARCHAR2, p_sys_id IN VARCHAR2, p_number IN VARCHAR2, p_alarm_step IN VARCHAR2, o_result OUT VARCHAR2);
  -- Incident Task zum Vorgang merken (ab 0.31)
  PROCEDURE set_task(p_corr IN VARCHAR2, p_sys_id IN VARCHAR2, p_number IN VARCHAR2, o_result OUT VARCHAR2);
  -- Incident wurde von BeyondFlow aufgeloest (ab 0.31)
  PROCEDURE set_resolved(p_corr IN VARCHAR2, o_result OUT VARCHAR2);
END cx_bf_tracking;
/

CREATE OR REPLACE PACKAGE BODY siebel.cx_bf_tracking AS

  FUNCTION step_name(p NUMBER) RETURN VARCHAR2 IS
  BEGIN
    RETURN CASE p WHEN 1 THEN 'CRM-Auftrag anlegen' WHEN 2 THEN 'SAP-Auftrag anlegen' WHEN 3 THEN 'SAP-Nummer an Salesforce melden' ELSE 'abgeschlossen' END;
  END;

  FUNCTION step_system(p NUMBER) RETURN VARCHAR2 IS
  BEGIN
    RETURN CASE p WHEN 1 THEN 'BeyondCRM' WHEN 2 THEN 'SAP S/4HANA' WHEN 3 THEN 'Salesforce' ELSE '-' END;
  END;

  FUNCTION utc(p_iso VARCHAR2) RETURN DATE IS
  BEGIN
    IF p_iso IS NULL THEN RETURN NULL; END IF;
    -- Salesforce: 2026-12-22T14:03:11.000+0000
    RETURN CAST(SYS_EXTRACT_UTC(TO_TIMESTAMP_TZ(p_iso, 'YYYY-MM-DD"T"HH24:MI:SS.FFTZHTZM')) AS DATE);
  EXCEPTION WHEN OTHERS THEN RETURN NULL;
  END;

  FUNCTION fmt(d DATE) RETURN VARCHAR2 IS
  BEGIN
    RETURN TO_CHAR(d, 'YYYY-MM-DD"T"HH24:MI:SS"Z"');
  END;

  PROCEDURE begin_track(p_opty IN VARCHAR2, p_label IN VARCHAR2, p_won_at IN VARCHAR2, o_corr OUT VARCHAR2) IS
    l_t0 DATE;
  BEGIN
    BEGIN
      SELECT corr_id INTO o_corr FROM siebel.cx_bf_track WHERE opty_ext_id = p_opty;
      RETURN;
    EXCEPTION WHEN NO_DATA_FOUND THEN NULL;
    END;
    l_t0 := LEAST(NVL(utc(p_won_at), SYSDATE), SYSDATE);
    FOR i IN 1 .. 5 LOOP
      o_corr := 'BF-' || TO_CHAR(SYSDATE, 'YYYYMMDD') || '-' || DBMS_RANDOM.STRING('X', 6);
      BEGIN
        INSERT INTO siebel.cx_bf_track (corr_id, opty_ext_id, label, t0, step, due_dt, status_cd)
        VALUES (o_corr, p_opty, SUBSTR(p_label, 1, 200), l_t0, 1, NULL, 'Laeuft');
        COMMIT;
        RETURN;
      EXCEPTION WHEN DUP_VAL_ON_INDEX THEN
        -- gleichzeitig angelegt (UNIQUE auf der Opportunity) oder ID schon vergeben
        BEGIN
          SELECT corr_id INTO o_corr FROM siebel.cx_bf_track WHERE opty_ext_id = p_opty;
          RETURN;
        EXCEPTION WHEN NO_DATA_FOUND THEN NULL;
        END;
      END;
    END LOOP;
    RAISE_APPLICATION_ERROR(-20300, 'Korrelations-ID konnte nicht vergeben werden');
  END begin_track;

  PROCEDURE link_order(p_corr IN VARCHAR2, p_order_num IN VARCHAR2, o_result OUT VARCHAR2) IS
    l_id VARCHAR2(15); l_created DATE;
  BEGIN
    SELECT row_id, created INTO l_id, l_created FROM siebel.s_order WHERE order_num = p_order_num AND ROWNUM = 1;
    UPDATE siebel.cx_bf_track
       SET order_id = l_id, order_num = p_order_num,
           t1 = NVL(t1, GREATEST(l_created, t0)), last_upd = SYSDATE
     WHERE corr_id = p_corr;
    o_result := CASE WHEN SQL%ROWCOUNT > 0 THEN 'OK' ELSE 'UNBEKANNT' END;
    COMMIT;
  EXCEPTION WHEN NO_DATA_FOUND THEN o_result := 'UNBEKANNT';
  END link_order;

  PROCEDURE corr_for_order(p_order_num IN VARCHAR2, o_corr OUT VARCHAR2) IS
  BEGIN
    SELECT corr_id INTO o_corr FROM (
      SELECT t.corr_id FROM siebel.cx_bf_track t WHERE t.order_num = p_order_num
      UNION ALL
      SELECT t.corr_id
        FROM siebel.cx_bf_track t
        JOIN siebel.s_ext_ref e ON e.tbl_name = 'S_ORDER' AND e.ext_sys_cd = 'SFDC' AND e.ext_id = t.opty_ext_id
        JOIN siebel.s_order o ON o.row_id = e.record_id
       WHERE o.order_num = p_order_num)
    WHERE ROWNUM = 1;
  EXCEPTION WHEN NO_DATA_FOUND THEN o_corr := '-';
  END corr_for_order;

  PROCEDURE note(p_corr IN VARCHAR2, p_order_num IN VARCHAR2, p_msg IN VARCHAR2, o_result OUT VARCHAR2) IS
    l_corr VARCHAR2(40) := p_corr;
  BEGIN
    IF (l_corr IS NULL OR l_corr = '-') AND p_order_num IS NOT NULL THEN corr_for_order(p_order_num, l_corr); END IF;
    UPDATE siebel.cx_bf_track SET last_err = SUBSTR(p_msg, 1, 2000), last_err_dt = SYSDATE, last_upd = SYSDATE
     WHERE corr_id = l_corr;
    o_result := CASE WHEN SQL%ROWCOUNT > 0 THEN 'OK' ELSE 'UNBEKANNT' END;
    COMMIT;
  END note;

  PROCEDURE overdue(p_sla1 IN VARCHAR2, p_sla2 IN VARCHAR2, p_sla3 IN VARCHAR2, o_json OUT VARCHAR2) IS
    a      json_array_t := json_array_t();
    o      json_object_t;
    l_sla1 NUMBER := NVL(TO_NUMBER(p_sla1), 15);
    l_sla2 NUMBER := NVL(TO_NUMBER(p_sla2), 30);
    l_sla3 NUMBER := NVL(TO_NUMBER(p_sla3), 10);
    l_ord  VARCHAR2(15); l_num VARCHAR2(30); l_created DATE; l_erp VARCHAR2(50);
    l_t1 DATE; l_t2 DATE; l_t3 DATE; l_step NUMBER; l_due DATE; l_msg VARCHAR2(2000); l_err VARCHAR2(2000);
    l_ob_status VARCHAR2(30); l_ob_err VARCHAR2(2000); l_ob_retry NUMBER; l_proc DATE;
    l_out DATE; l_hash VARCHAR2(64);
  BEGIN
    FOR r IN (SELECT * FROM siebel.cx_bf_track WHERE step < 4 ORDER BY t0 FOR UPDATE SKIP LOCKED) LOOP
      l_ord := r.order_id; l_num := r.order_num; l_erp := r.sap_vbeln;
      l_t1 := r.t1; l_t2 := r.t2; l_t3 := r.t3;
      l_msg := NULL; l_err := NULL; l_proc := NULL; l_out := NULL; l_hash := NULL; l_ob_status := NULL; l_ob_err := NULL; l_ob_retry := NULL;

      -- T1: CRM-Auftrag zur Opportunity
      IF l_ord IS NULL THEN
        BEGIN
          SELECT o.row_id, o.order_num, o.created INTO l_ord, l_num, l_created
            FROM siebel.s_ext_ref e JOIN siebel.s_order o ON o.row_id = e.record_id
           WHERE e.tbl_name = 'S_ORDER' AND e.ext_sys_cd = 'SFDC' AND e.ext_id = r.opty_ext_id AND ROWNUM = 1;
          l_t1 := NVL(l_t1, GREATEST(l_created, r.t0));
        EXCEPTION WHEN NO_DATA_FOUND THEN NULL;
        END;
      END IF;

      -- T2: SAP-Auftrag angelegt
      IF l_ord IS NOT NULL AND l_t2 IS NULL THEN
        SELECT MAX(erp_order_num) INTO l_erp FROM siebel.s_order WHERE row_id = l_ord;
        IF l_erp IS NOT NULL THEN
          SELECT MAX(processed_dt) INTO l_proc FROM siebel.s_int_outbox
           WHERE ext_sys_cd = 'SAP_S4' AND tbl_name = 'S_ORDER' AND record_id = l_ord AND status_cd = 'Verarbeitet';
          l_t2 := GREATEST(NVL(l_proc, SYSDATE), NVL(l_t1, r.t0));
          l_t1 := NVL(l_t1, l_t2);
        END IF;
      END IF;

      -- T3: Salesforce hat den Stand mit SAP-Nummer erhalten
      IF l_t2 IS NOT NULL AND l_t3 IS NULL THEN
        BEGIN
          SELECT last_out_dt, crm_hash INTO l_out, l_hash FROM siebel.cx_bf_sync_state
           WHERE tbl_name = 'S_ORDER' AND row_id = l_ord AND ext_sys_cd = 'SFDC';
          IF l_out >= l_t2 AND l_hash = siebel.cx_bf_sfdc.order_hash(l_ord) THEN l_t3 := l_out; END IF;
        EXCEPTION WHEN NO_DATA_FOUND THEN NULL;
        END;
      END IF;

      l_step := CASE WHEN l_t1 IS NULL THEN 1 WHEN l_t2 IS NULL THEN 2 WHEN l_t3 IS NULL THEN 3 ELSE 4 END;
      l_due  := CASE l_step WHEN 1 THEN r.t0 + l_sla1 / 1440 WHEN 2 THEN l_t1 + l_sla2 / 1440 WHEN 3 THEN l_t2 + l_sla3 / 1440 END;

      UPDATE siebel.cx_bf_track
         SET order_id = l_ord, order_num = l_num, sap_vbeln = l_erp, t1 = l_t1, t2 = l_t2, t3 = l_t3,
             step = l_step, due_dt = l_due,
             status_cd = CASE WHEN l_step = 4 THEN 'Abgeschlossen' WHEN SYSDATE > l_due THEN 'Ueberfaellig' ELSE 'Laeuft' END,
             last_err = CASE WHEN l_step <> r.step THEN NULL ELSE last_err END,
             last_upd = SYSDATE
       WHERE corr_id = r.corr_id;

      IF l_step < 4 AND SYSDATE > l_due AND NVL(r.alarm_step, 0) <> l_step AND a.get_size < 20 THEN
        l_msg := CASE WHEN l_step = r.step THEN r.last_err END;
        l_err := l_msg;
        IF l_step = 2 THEN
          BEGIN
            SELECT status_cd, err_msg, NVL(retry_cnt, 0) INTO l_ob_status, l_ob_err, l_ob_retry FROM (
              SELECT status_cd, err_msg, retry_cnt FROM siebel.s_int_outbox
               WHERE ext_sys_cd = 'SAP_S4' AND tbl_name = 'S_ORDER' AND record_id = l_ord ORDER BY created DESC)
             WHERE ROWNUM = 1;
            l_msg := 'Outbox-Status ' || l_ob_status || ', Versuche ' || l_ob_retry
                     || CASE WHEN l_ob_err IS NOT NULL THEN ': ' || l_ob_err END;
            l_err := NVL(l_ob_err, l_err);
          EXCEPTION WHEN NO_DATA_FOUND THEN
            l_msg := NVL(l_msg, 'Kein Outbox-Eintrag zum Auftrag ' || l_num || ' - Auftrag wurde nicht an SAP uebergeben');
          END;
        END IF;
        IF l_msg IS NULL THEN
          l_msg := CASE l_step
                     WHEN 1 THEN 'Zur Opportunity gibt es noch keinen CRM-Auftrag'
                     WHEN 3 THEN 'Salesforce-Opportunity hat die SAP-Nummer ' || l_erp || ' noch nicht erhalten'
                   END;
        END IF;
        o := json_object_t();
        o.put('source', 'soll-zeit');
        o.put('correlationId', r.corr_id);
        o.put('step', l_step);
        o.put('stepName', step_name(l_step));
        o.put('system', step_system(l_step));
        o.put('message', l_msg);
        -- konkreter Fehler (leer = Vorgang haengt ohne bekannte Ursache)
        o.put('error', l_err);
        o.put('label', r.label);
        o.put('oppId', r.opty_ext_id);
        o.put('orderNum', l_num);
        o.put('sapVbeln', l_erp);
        o.put('since', fmt(CASE l_step WHEN 1 THEN r.t0 WHEN 2 THEN l_t1 ELSE l_t2 END));
        o.put('due', fmt(l_due));
        o.put('slaMin', CASE l_step WHEN 1 THEN l_sla1 WHEN 2 THEN l_sla2 ELSE l_sla3 END);
        a.append(o);
      END IF;
    END LOOP;
    COMMIT;
    o_json := a.to_string;
  END overdue;

  PROCEDURE incident_of(p_corr IN VARCHAR2, o_sys_id OUT VARCHAR2, o_number OUT VARCHAR2, o_label OUT VARCHAR2, o_opty OUT VARCHAR2) IS
  BEGIN
    SELECT inc_sys_id, inc_number, label, opty_ext_id INTO o_sys_id, o_number, o_label, o_opty
      FROM siebel.cx_bf_track WHERE corr_id = p_corr;
  EXCEPTION WHEN NO_DATA_FOUND THEN o_sys_id := NULL; o_number := NULL; o_label := NULL; o_opty := NULL;
  END incident_of;

  PROCEDURE set_incident(p_corr IN VARCHAR2, p_sys_id IN VARCHAR2, p_number IN VARCHAR2, p_alarm_step IN VARCHAR2, o_result OUT VARCHAR2) IS
    l_step NUMBER := NVL(TO_NUMBER(p_alarm_step), 0);
  BEGIN
    UPDATE siebel.cx_bf_track
       SET inc_sys_id = NVL(p_sys_id, inc_sys_id), inc_number = NVL(p_number, inc_number),
           alarm_step = CASE WHEN l_step > 0 THEN l_step ELSE alarm_step END,
           alarm_dt = SYSDATE, last_upd = SYSDATE
     WHERE corr_id = p_corr;
    o_result := CASE WHEN SQL%ROWCOUNT > 0 THEN 'OK' ELSE 'UNBEKANNT' END;
    COMMIT;
  END set_incident;

  PROCEDURE set_task(p_corr IN VARCHAR2, p_sys_id IN VARCHAR2, p_number IN VARCHAR2, o_result OUT VARCHAR2) IS
  BEGIN
    UPDATE siebel.cx_bf_track SET task_sys_id = p_sys_id, task_number = p_number, last_upd = SYSDATE
     WHERE corr_id = p_corr;
    o_result := CASE WHEN SQL%ROWCOUNT > 0 THEN 'OK' ELSE 'UNBEKANNT' END;
    COMMIT;
  END set_task;

  PROCEDURE set_resolved(p_corr IN VARCHAR2, o_result OUT VARCHAR2) IS
  BEGIN
    UPDATE siebel.cx_bf_track SET res_dt = SYSDATE, last_upd = SYSDATE WHERE corr_id = p_corr;
    o_result := CASE WHEN SQL%ROWCOUNT > 0 THEN 'OK' ELSE 'UNBEKANNT' END;
    COMMIT;
  END set_resolved;

END cx_bf_tracking;
/

GRANT EXECUTE ON siebel.cx_bf_tracking TO beyondflow;

-- Kontrolle: Tabelle CX_BF_TRACK sowie Paket und Paketrumpf CX_BF_TRACKING, alle VALID
SELECT object_name, object_type, status FROM all_objects WHERE owner = 'SIEBEL' AND object_name IN ('CX_BF_TRACK', 'CX_BF_TRACKING') ORDER BY object_name, object_type;
