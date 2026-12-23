SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: entry_must_balance(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.entry_must_balance() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM postings p JOIN accounts a ON a.id = p.account_id WHERE p.entry_id = NEW.entry_id
             GROUP BY a.currency HAVING SUM(p.amount) <> 0) THEN
    RAISE EXCEPTION 'entry % does not balance', NEW.entry_id USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END $$;


--
-- Name: ledger_is_append_only(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ledger_is_append_only() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION 'the ledger is append-only: book a correction' USING ERRCODE = 'check_violation';
END $$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: accounts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.accounts (
    id bigint NOT NULL,
    merchant_id bigint,
    kind text NOT NULL,
    currency text NOT NULL,
    balance bigint,
    CONSTRAINT accounts_balance CHECK (((merchant_id IS NULL) = (balance IS NULL)))
);


--
-- Name: accounts_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.accounts_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: accounts_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.accounts_id_seq OWNED BY public.accounts.id;


--
-- Name: ar_internal_metadata; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ar_internal_metadata (
    key character varying NOT NULL,
    value character varying,
    created_at timestamp(6) without time zone NOT NULL,
    updated_at timestamp(6) without time zone NOT NULL
);


--
-- Name: discrepancies; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.discrepancies (
    id bigint NOT NULL,
    kind text NOT NULL,
    reference text NOT NULL,
    details text NOT NULL,
    resolved_at timestamp(6) without time zone,
    note text,
    created_at timestamp(6) without time zone DEFAULT now() NOT NULL
);


--
-- Name: discrepancies_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.discrepancies_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: discrepancies_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.discrepancies_id_seq OWNED BY public.discrepancies.id;


--
-- Name: entries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.entries (
    id bigint NOT NULL,
    kind text NOT NULL,
    reference text NOT NULL,
    created_at timestamp(6) without time zone DEFAULT now() NOT NULL
);


--
-- Name: entries_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.entries_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: entries_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.entries_id_seq OWNED BY public.entries.id;


--
-- Name: events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.events (
    id bigint NOT NULL,
    uid text NOT NULL,
    merchant_id bigint NOT NULL,
    kind text NOT NULL,
    payload jsonb NOT NULL,
    delivery text DEFAULT 'pending'::text NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    next_attempt_at timestamp(6) without time zone,
    last_error text,
    created_at timestamp(6) without time zone DEFAULT now() NOT NULL,
    CONSTRAINT events_delivery CHECK ((delivery = ANY (ARRAY['none'::text, 'pending'::text, 'delivered'::text, 'dead'::text])))
);


--
-- Name: events_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.events_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: events_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.events_id_seq OWNED BY public.events.id;


--
-- Name: idempotency_keys; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.idempotency_keys (
    merchant_id bigint NOT NULL,
    key text NOT NULL,
    fingerprint text NOT NULL,
    operation_id bigint,
    created_at timestamp(6) without time zone DEFAULT now() NOT NULL
);


--
-- Name: merchants; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.merchants (
    id bigint NOT NULL,
    uid text NOT NULL,
    name text NOT NULL,
    api_key_digest text NOT NULL,
    webhook_url text,
    fee_bps integer DEFAULT 290 NOT NULL,
    fee_fixed bigint DEFAULT 30 NOT NULL,
    created_at timestamp(6) without time zone DEFAULT now() NOT NULL
);


--
-- Name: merchants_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.merchants_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: merchants_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.merchants_id_seq OWNED BY public.merchants.id;


--
-- Name: operations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.operations (
    id bigint NOT NULL,
    uid text NOT NULL,
    merchant_id bigint NOT NULL,
    payment_id bigint,
    kind text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    amount bigint NOT NULL,
    currency text NOT NULL,
    provider_ref text,
    failure_code text,
    attempts integer DEFAULT 0 NOT NULL,
    next_attempt_at timestamp(6) without time zone,
    last_error text,
    finished_at timestamp(6) without time zone,
    settled_at timestamp(6) without time zone,
    created_at timestamp(6) without time zone DEFAULT now() NOT NULL,
    CONSTRAINT operations_amount CHECK ((amount > 0)),
    CONSTRAINT operations_kind CHECK ((kind = ANY (ARRAY['charge'::text, 'authorize'::text, 'capture'::text, 'void'::text, 'refund'::text, 'payout'::text]))),
    CONSTRAINT operations_payment CHECK (((kind = 'payout'::text) = (payment_id IS NULL))),
    CONSTRAINT operations_status CHECK ((status = ANY (ARRAY['pending'::text, 'succeeded'::text, 'failed'::text])))
);


--
-- Name: operations_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.operations_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: operations_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.operations_id_seq OWNED BY public.operations.id;


--
-- Name: payments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payments (
    id bigint NOT NULL,
    uid text NOT NULL,
    merchant_id bigint NOT NULL,
    status text DEFAULT 'processing'::text NOT NULL,
    amount bigint NOT NULL,
    captured_amount bigint DEFAULT 0 NOT NULL,
    refunded_amount bigint DEFAULT 0 NOT NULL,
    fee bigint DEFAULT 0 NOT NULL,
    currency text NOT NULL,
    source text NOT NULL,
    description text,
    provider_ref text,
    failure_code text,
    version integer DEFAULT 1 NOT NULL,
    available_at timestamp(6) without time zone,
    released_at timestamp(6) without time zone,
    created_at timestamp(6) without time zone DEFAULT now() NOT NULL,
    CONSTRAINT payments_amounts CHECK (((amount > 0) AND ((captured_amount >= 0) AND (captured_amount <= amount)) AND ((refunded_amount >= 0) AND (refunded_amount <= captured_amount)))),
    CONSTRAINT payments_status CHECK ((status = ANY (ARRAY['processing'::text, 'authorized'::text, 'captured'::text, 'canceled'::text, 'failed'::text])))
);


--
-- Name: payments_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.payments_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: payments_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.payments_id_seq OWNED BY public.payments.id;


--
-- Name: postings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.postings (
    id bigint NOT NULL,
    entry_id bigint NOT NULL,
    account_id bigint NOT NULL,
    amount bigint NOT NULL,
    CONSTRAINT postings_amount CHECK ((amount <> 0))
);


--
-- Name: postings_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.postings_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: postings_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.postings_id_seq OWNED BY public.postings.id;


--
-- Name: provider_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.provider_events (
    uid text NOT NULL,
    payload jsonb NOT NULL,
    created_at timestamp(6) without time zone DEFAULT now() NOT NULL
);


--
-- Name: schema_migrations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schema_migrations (
    version character varying NOT NULL
);


--
-- Name: settlement_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.settlement_lines (
    report_id bigint NOT NULL,
    line_no integer NOT NULL,
    line jsonb NOT NULL,
    outcome text NOT NULL
);


--
-- Name: settlement_reports; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.settlement_reports (
    id bigint NOT NULL,
    uid text NOT NULL,
    closed_at timestamp(6) without time zone NOT NULL,
    line_count integer NOT NULL,
    completed_at timestamp(6) without time zone,
    created_at timestamp(6) without time zone DEFAULT now() NOT NULL
);


--
-- Name: settlement_reports_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.settlement_reports_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: settlement_reports_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.settlement_reports_id_seq OWNED BY public.settlement_reports.id;


--
-- Name: accounts id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.accounts ALTER COLUMN id SET DEFAULT nextval('public.accounts_id_seq'::regclass);


--
-- Name: discrepancies id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discrepancies ALTER COLUMN id SET DEFAULT nextval('public.discrepancies_id_seq'::regclass);


--
-- Name: entries id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.entries ALTER COLUMN id SET DEFAULT nextval('public.entries_id_seq'::regclass);


--
-- Name: events id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.events ALTER COLUMN id SET DEFAULT nextval('public.events_id_seq'::regclass);


--
-- Name: merchants id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.merchants ALTER COLUMN id SET DEFAULT nextval('public.merchants_id_seq'::regclass);


--
-- Name: operations id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.operations ALTER COLUMN id SET DEFAULT nextval('public.operations_id_seq'::regclass);


--
-- Name: payments id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments ALTER COLUMN id SET DEFAULT nextval('public.payments_id_seq'::regclass);


--
-- Name: postings id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.postings ALTER COLUMN id SET DEFAULT nextval('public.postings_id_seq'::regclass);


--
-- Name: settlement_reports id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settlement_reports ALTER COLUMN id SET DEFAULT nextval('public.settlement_reports_id_seq'::regclass);


--
-- Name: accounts accounts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.accounts
    ADD CONSTRAINT accounts_pkey PRIMARY KEY (id);


--
-- Name: ar_internal_metadata ar_internal_metadata_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ar_internal_metadata
    ADD CONSTRAINT ar_internal_metadata_pkey PRIMARY KEY (key);


--
-- Name: discrepancies discrepancies_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.discrepancies
    ADD CONSTRAINT discrepancies_pkey PRIMARY KEY (id);


--
-- Name: entries entries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.entries
    ADD CONSTRAINT entries_pkey PRIMARY KEY (id);


--
-- Name: events events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.events
    ADD CONSTRAINT events_pkey PRIMARY KEY (id);


--
-- Name: idempotency_keys idempotency_keys_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.idempotency_keys
    ADD CONSTRAINT idempotency_keys_pkey PRIMARY KEY (merchant_id, key);


--
-- Name: merchants merchants_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.merchants
    ADD CONSTRAINT merchants_pkey PRIMARY KEY (id);


--
-- Name: operations operations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.operations
    ADD CONSTRAINT operations_pkey PRIMARY KEY (id);


--
-- Name: payments payments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_pkey PRIMARY KEY (id);


--
-- Name: postings postings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.postings
    ADD CONSTRAINT postings_pkey PRIMARY KEY (id);


--
-- Name: provider_events provider_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.provider_events
    ADD CONSTRAINT provider_events_pkey PRIMARY KEY (uid);


--
-- Name: schema_migrations schema_migrations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schema_migrations
    ADD CONSTRAINT schema_migrations_pkey PRIMARY KEY (version);


--
-- Name: settlement_lines settlement_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settlement_lines
    ADD CONSTRAINT settlement_lines_pkey PRIMARY KEY (report_id, line_no);


--
-- Name: settlement_reports settlement_reports_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settlement_reports
    ADD CONSTRAINT settlement_reports_pkey PRIMARY KEY (id);


--
-- Name: index_accounts_on_merchant_id_and_kind_and_currency; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_accounts_on_merchant_id_and_kind_and_currency ON public.accounts USING btree (merchant_id, kind, currency) NULLS NOT DISTINCT;


--
-- Name: index_discrepancies_on_kind_and_reference; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_discrepancies_on_kind_and_reference ON public.discrepancies USING btree (kind, reference);


--
-- Name: index_entries_on_kind_and_reference; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_entries_on_kind_and_reference ON public.entries USING btree (kind, reference);


--
-- Name: index_events_on_merchant_id_and_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_events_on_merchant_id_and_id ON public.events USING btree (merchant_id, id);


--
-- Name: index_events_on_next_attempt_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_events_on_next_attempt_at ON public.events USING btree (next_attempt_at) WHERE (delivery = 'pending'::text);


--
-- Name: index_events_on_uid; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_events_on_uid ON public.events USING btree (uid);


--
-- Name: index_idempotency_keys_on_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_idempotency_keys_on_created_at ON public.idempotency_keys USING btree (created_at);


--
-- Name: index_merchants_on_api_key_digest; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_merchants_on_api_key_digest ON public.merchants USING btree (api_key_digest);


--
-- Name: index_merchants_on_uid; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_merchants_on_uid ON public.merchants USING btree (uid);


--
-- Name: index_operations_on_merchant_id_and_kind_and_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_operations_on_merchant_id_and_kind_and_id ON public.operations USING btree (merchant_id, kind, id);


--
-- Name: index_operations_on_next_attempt_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_operations_on_next_attempt_at ON public.operations USING btree (next_attempt_at) WHERE (status = 'pending'::text);


--
-- Name: index_operations_on_payment_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_operations_on_payment_id ON public.operations USING btree (payment_id);


--
-- Name: index_operations_on_uid; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_operations_on_uid ON public.operations USING btree (uid);


--
-- Name: index_payments_on_available_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payments_on_available_at ON public.payments USING btree (available_at) WHERE ((available_at IS NOT NULL) AND (released_at IS NULL));


--
-- Name: index_payments_on_merchant_id_and_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_payments_on_merchant_id_and_id ON public.payments USING btree (merchant_id, id);


--
-- Name: index_payments_on_uid; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_payments_on_uid ON public.payments USING btree (uid);


--
-- Name: index_postings_on_account_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_postings_on_account_id ON public.postings USING btree (account_id);


--
-- Name: index_postings_on_entry_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX index_postings_on_entry_id ON public.postings USING btree (entry_id);


--
-- Name: index_settlement_reports_on_uid; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX index_settlement_reports_on_uid ON public.settlement_reports USING btree (uid);


--
-- Name: operations_one_at_a_time; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX operations_one_at_a_time ON public.operations USING btree (payment_id) WHERE ((status = 'pending'::text) AND (kind = ANY (ARRAY['charge'::text, 'authorize'::text, 'capture'::text, 'void'::text])));


--
-- Name: operations_unsettled; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX operations_unsettled ON public.operations USING btree (finished_at) WHERE ((status = 'succeeded'::text) AND (settled_at IS NULL) AND (kind = ANY (ARRAY['charge'::text, 'capture'::text, 'refund'::text])));


--
-- Name: entries entries_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER entries_append_only BEFORE DELETE OR UPDATE ON public.entries FOR EACH ROW EXECUTE FUNCTION public.ledger_is_append_only();


--
-- Name: postings postings_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER postings_append_only BEFORE DELETE OR UPDATE ON public.postings FOR EACH ROW EXECUTE FUNCTION public.ledger_is_append_only();


--
-- Name: postings postings_balance; Type: TRIGGER; Schema: public; Owner: -
--

CREATE CONSTRAINT TRIGGER postings_balance AFTER INSERT ON public.postings DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.entry_must_balance();


--
-- Name: postings fk_rails_317b87bc60; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.postings
    ADD CONSTRAINT fk_rails_317b87bc60 FOREIGN KEY (account_id) REFERENCES public.accounts(id);


--
-- Name: accounts fk_rails_36a7f46cae; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.accounts
    ADD CONSTRAINT fk_rails_36a7f46cae FOREIGN KEY (merchant_id) REFERENCES public.merchants(id);


--
-- Name: idempotency_keys fk_rails_3994ce51e9; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.idempotency_keys
    ADD CONSTRAINT fk_rails_3994ce51e9 FOREIGN KEY (operation_id) REFERENCES public.operations(id);


--
-- Name: postings fk_rails_454e1978be; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.postings
    ADD CONSTRAINT fk_rails_454e1978be FOREIGN KEY (entry_id) REFERENCES public.entries(id);


--
-- Name: events fk_rails_47ed2dd46d; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.events
    ADD CONSTRAINT fk_rails_47ed2dd46d FOREIGN KEY (merchant_id) REFERENCES public.merchants(id);


--
-- Name: settlement_lines fk_rails_83373d258a; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settlement_lines
    ADD CONSTRAINT fk_rails_83373d258a FOREIGN KEY (report_id) REFERENCES public.settlement_reports(id);


--
-- Name: idempotency_keys fk_rails_c7488e5117; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.idempotency_keys
    ADD CONSTRAINT fk_rails_c7488e5117 FOREIGN KEY (merchant_id) REFERENCES public.merchants(id);


--
-- Name: operations fk_rails_cfdc9f4299; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.operations
    ADD CONSTRAINT fk_rails_cfdc9f4299 FOREIGN KEY (payment_id) REFERENCES public.payments(id);


--
-- Name: payments fk_rails_d6211be8c8; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT fk_rails_d6211be8c8 FOREIGN KEY (merchant_id) REFERENCES public.merchants(id);


--
-- Name: operations fk_rails_fcbb604460; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.operations
    ADD CONSTRAINT fk_rails_fcbb604460 FOREIGN KEY (merchant_id) REFERENCES public.merchants(id);


--
-- PostgreSQL database dump complete
--

SET search_path TO "$user", public;

INSERT INTO "schema_migrations" (version) VALUES
('20261224100001');

