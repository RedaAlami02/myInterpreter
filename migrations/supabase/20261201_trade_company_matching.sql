-- A trade typed by hand was rejected unless the company name matched
-- public.company.name byte for byte: "delta holding" answered "Unknown
-- company" and "DELTA HOLDING " answered "Invalid trade input". The web form
-- is a free-text field with an autocomplete list, so typing is normal, and the
-- only feedback was the generic "Impossible d'enregistrer cet achat".
--
-- The stored name stays canonical: when the typed text matches exactly one
-- company ignoring case and surrounding spaces, that company's own spelling is
-- used everywhere — the holding, the purchase log and the idempotency record —
-- so a retry with either spelling is still the same trade.

CREATE OR REPLACE FUNCTION portfolio_private.record_trade(
    p_request_id uuid, p_side text, p_c_name text,
    p_quantity numeric, p_price numeric)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
    owner_id uuid := auth.uid();
    requested text := btrim(regexp_replace(coalesce(p_c_name, ''), '\s+', ' ', 'g'));
    canonical text;
    candidates integer;
    old_request portfolio_private.trade_requests%ROWTYPE;
    holding public.portefeuille%ROWTYPE;
BEGIN
    IF owner_id IS NULL OR auth.role() IS DISTINCT FROM 'authenticated' THEN
        RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
    END IF;
    IF p_request_id IS NULL OR p_side IS NULL OR p_side NOT IN ('buy','sell')
       OR requested = '' OR length(requested) > 200
       OR p_quantity IS NULL OR NOT (p_quantity > 0 AND p_quantity <= 1000000000000)
       OR p_price IS NULL OR NOT (p_price > 0 AND p_price <= 1000000000000)
       OR scale(p_quantity) > 8 OR scale(p_price) > 8 THEN
        RAISE EXCEPTION 'Invalid trade input' USING ERRCODE = '22023';
    END IF;
    -- Resolve a typed name to the stored spelling when exactly one company
    -- matches ignoring case; an ambiguous or unknown name keeps the strict
    -- behaviour below.
    SELECT count(*), min(c.name) INTO candidates, canonical
      FROM public.company c
     WHERE lower(c.name) = lower(requested);
    IF candidates = 1 THEN
        requested := canonical;
    END IF;
    -- Serialize trades for one owner, including empty-position first buys and
    -- concurrent retries. Other owners remain independent.
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(owner_id::text, 73));
    SELECT * INTO old_request FROM portfolio_private.trade_requests
        WHERE user_id = owner_id AND request_id = p_request_id;
    IF FOUND THEN
        IF (old_request.side,old_request.c_name,old_request.quantity,old_request.price)
           IS DISTINCT FROM (p_side,requested,p_quantity,p_price) THEN
            RAISE EXCEPTION 'Request identifier reused with different trade' USING ERRCODE = '22023';
        END IF;
        RETURN p_request_id;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.company WHERE name = requested) THEN
        RAISE EXCEPTION 'Unknown company' USING ERRCODE = '22023';
    END IF;
    SELECT * INTO holding FROM public.portefeuille
        WHERE user_id = owner_id AND c_name = requested FOR UPDATE;
    IF p_side = 'buy' THEN
        INSERT INTO public.achats(id,user_id,c_name,number,prix_achat)
            VALUES(p_request_id,owner_id,requested,p_quantity,p_price);
        INSERT INTO public.portefeuille(user_id,c_name,quantity,total_cost)
            VALUES(owner_id,requested,p_quantity,p_quantity*p_price)
            ON CONFLICT(user_id,c_name) DO UPDATE SET
                quantity = public.portefeuille.quantity + EXCLUDED.quantity,
                total_cost = public.portefeuille.total_cost + EXCLUDED.total_cost;
    ELSE
        IF holding.id IS NULL OR p_quantity > holding.quantity THEN
            RAISE EXCEPTION 'Insufficient holding quantity' USING ERRCODE = '22023';
        END IF;
        INSERT INTO public.ventes(id,user_id,c_name,number,prix_vente)
            VALUES(p_request_id,owner_id,requested,p_quantity,p_price);
        IF p_quantity = holding.quantity THEN
            DELETE FROM public.portefeuille WHERE id = holding.id;
        ELSE
            -- Preserve the apps' existing weighted-average remaining cost.
            -- No FIFO, commission or tax calculation is changed by this RPC.
            UPDATE public.portefeuille SET quantity = holding.quantity - p_quantity,
                total_cost = holding.total_cost * ((holding.quantity - p_quantity) / holding.quantity)
                WHERE id = holding.id;
        END IF;
    END IF;
    INSERT INTO portfolio_private.trade_requests VALUES
        (owner_id,p_request_id,p_side,requested,p_quantity,p_price);
    RETURN p_request_id;
END $function$;
