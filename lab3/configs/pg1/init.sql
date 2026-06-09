-- Replication user (used by pg2 standby and pgpool sr_check)
CREATE USER replicator WITH REPLICATION ENCRYPTED PASSWORD 'replicator_password';

-- Primary test table for demonstrating read/write operations
CREATE TABLE test_data (
    id SERIAL PRIMARY KEY,
    data TEXT NOT NULL,
    created_at TIMESTAMP DEFAULT NOW(),
    source TEXT DEFAULT 'pg1-primary'
);

-- Second table for demonstrating multi-table writes and transactions
CREATE TABLE test_audit (
    id SERIAL PRIMARY KEY,
    test_data_id INTEGER NOT NULL REFERENCES test_data(id) ON DELETE CASCADE,
    action TEXT NOT NULL,
    details TEXT NOT NULL,
    actor TEXT NOT NULL,
    created_at TIMESTAMP DEFAULT NOW()
);

-- Initial data
INSERT INTO test_data (data, source) VALUES
    ('record_1', 'init.sql'),
    ('record_2', 'init.sql'),
    ('record_3', 'init.sql');

INSERT INTO test_audit (test_data_id, action, details, actor)
SELECT id, 'seed_insert', data, 'init.sql'
FROM test_data;
