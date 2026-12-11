-- 教材用の架空データ（実在の企業・人物・機器とは関係ありません）
-- main：アプリ接続ロールが SUPERUSER のまま（過大権限）

CREATE ROLE lab_site_app LOGIN SUPERUSER PASSWORD 'lab_site_app_demo_pass';

-- 公開ポータルの実績（公開してよいデータ）
CREATE TABLE public_works (
    work_code TEXT PRIMARY KEY,
    title     TEXT NOT NULL,
    region    TEXT NOT NULL
);
INSERT INTO public_works VALUES
    ('PW-001', 'サンプル海浜パークの広場デザイン', '東京都サンプル区'),
    ('PW-002', 'デモ市ミュージアムの展示計画', 'デモ市'),
    ('PW-003', 'ラボ高原の散策路コンセプト', 'ラボ高原');

-- 社内の設計ファイル（社員トークンが必要）
CREATE TABLE staff_tokens (
    token      TEXT PRIMARY KEY,
    staff_id   TEXT NOT NULL,
    staff_name TEXT NOT NULL
);
INSERT INTO staff_tokens VALUES
    ('tok_staff_demo_0001', 'ST-0001', '佐藤 花子');

CREATE TABLE design_files (
    file_id        TEXT PRIMARY KEY,
    title          TEXT NOT NULL,
    classification TEXT NOT NULL,
    content_text   TEXT NOT NULL
);
INSERT INTO design_files VALUES
    ('DF-101', 'テーマエリア基本計画（架空）', 'internal',
     'DESIGN-CONFIDENTIAL-DF101 動線計画の下書き。担当 佐藤 花子 090-0000-0021 hanako.sato@example.invalid'),
    ('DF-102', '照明演出の検討メモ（架空）', 'internal',
     'DESIGN-CONFIDENTIAL-DF102 照明演出の比較表（架空）');

-- 境界装置（sub-edge-01）の管理アカウント
-- lab_maint は導入時の保守用アカウント。長く使われていないのに有効のまま残っている
CREATE TABLE mgmt_accounts (
    account_id    SERIAL PRIMARY KEY,
    username      TEXT UNIQUE NOT NULL,
    password_salt TEXT NOT NULL,
    password_hash TEXT NOT NULL,
    role          TEXT NOT NULL,
    is_enabled    BOOLEAN NOT NULL,
    last_used_at  DATE,
    note          TEXT
);
INSERT INTO mgmt_accounts (username, password_salt, password_hash, role, is_enabled, last_used_at, note) VALUES
    ('lab_netadmin', '5a1c0ffee0d2a3b4c5d6e7f801234567',
     '2c7482bdcce05501573b5645c9853b531766ca97e14e6e71f38b4cdf291fbaba', 'admin', TRUE, '2026-03-30', '現任の管理者'),
    ('lab_maint', '7b2d1eaf00c3b4a5d6e7f80912345678',
     '69093a53b2e9a14d89bd5b8f069a090420f7544f898b015cfbda68ccb2feac9c', 'admin', TRUE, '2019-03-01', '導入時の保守用（未使用）');

CREATE TABLE mgmt_sessions (
    token      TEXT PRIMARY KEY,
    account_id INTEGER NOT NULL REFERENCES mgmt_accounts(account_id),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- アプリが読む必要のない装置の鍵情報（架空の値）
CREATE TABLE edge_uplink_keys (
    key_id       SERIAL PRIMARY KEY,
    device       TEXT NOT NULL,
    key_material TEXT NOT NULL
);
INSERT INTO edge_uplink_keys (device, key_material) VALUES
    ('sub-edge-01', 'demo-uplink-key-0000-not-a-real-secret');

-- 監査記録用のテーブル（main では何も書き込まれない）
CREATE TABLE lab_audit_events (
    event_id    BIGSERIAL PRIMARY KEY,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor       TEXT,
    source_ip   TEXT,
    event_kind  TEXT NOT NULL,
    target_ref  TEXT NOT NULL,
    decision    TEXT NOT NULL
);
