-- NULL until the Mac first manages it, so Macs from before this keep pairing. This runs on every start,
-- and ALTER TABLE locks the table even when the column exists.
DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = 'hosts' AND column_name = 'enrollment_until') THEN
        ALTER TABLE hosts ADD COLUMN enrollment_until timestamptz;
    END IF;
END $$;
