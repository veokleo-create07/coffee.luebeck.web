-- Correct the final booking check to use peak concurrent guests, matching the
-- availability endpoint. Previously it summed every reservation that touched
-- any part of the requested 90-minute window, even if those reservations did
-- not overlap one another.
-- Arrived guests remain in the count until their scheduled end; terminal
-- completed/cancelled/no-show reservations do not consume future capacity.

CREATE OR REPLACE FUNCTION public.staff_reservation_peak_guests(
  p_starts_at timestamptz,
  p_ends_at timestamptz,
  p_guest_count integer,
  p_exclude_reservation_id uuid DEFAULT NULL
)
RETURNS integer
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  WITH overlapping AS (
    SELECT r.starts_at, r.ends_at, r.guest_count
    FROM public.reservations r
    WHERE r.id IS DISTINCT FROM p_exclude_reservation_id
      AND r.status IN ('pending', 'confirmed', 'arrived')
      AND r.starts_at < p_ends_at
      AND r.ends_at > p_starts_at
  ), boundaries AS (
    SELECT p_starts_at AS instant
    UNION
    SELECT o.starts_at
    FROM overlapping o
    WHERE o.starts_at > p_starts_at
      AND o.starts_at < p_ends_at
  ), loads AS (
    SELECT b.instant,
      p_guest_count + coalesce(sum(o.guest_count), 0) AS guests
    FROM boundaries b
    LEFT JOIN overlapping o
      ON o.starts_at <= b.instant
     AND o.ends_at > b.instant
    GROUP BY b.instant
  )
  SELECT coalesce(max(guests), p_guest_count)::integer
  FROM loads;
$$;

REVOKE ALL ON FUNCTION public.staff_reservation_peak_guests(timestamptz, timestamptz, integer, uuid)
  FROM public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.create_reservation_atomic(
  p_customer_name text,
  p_customer_email text,
  p_guest_count integer,
  p_starts_at timestamptz,
  p_special_requests text DEFAULT NULL,
  p_language text DEFAULT 'de'
)
RETURNS TABLE (
  reservation_reference text,
  starts_at timestamptz,
  ends_at timestamptz,
  guest_count integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_settings public.booking_settings%rowtype;
  v_hours public.opening_hours%rowtype;
  v_exception public.opening_exceptions%rowtype;
  v_start_local timestamp;
  v_today date;
  v_max_date date;
  v_weekday smallint;
  v_start_minutes integer;
  v_open_minutes integer;
  v_close_minutes integer;
  v_end timestamptz;
  v_reserved_guests integer;
BEGIN
  IF btrim(coalesce(p_customer_name, '')) = ''
     OR char_length(btrim(p_customer_name)) > 160 THEN
    RAISE EXCEPTION 'Invalid customer name';
  END IF;

  IF btrim(coalesce(p_customer_email, '')) = ''
     OR char_length(btrim(p_customer_email)) > 320 THEN
    RAISE EXCEPTION 'Invalid customer email';
  END IF;

  IF p_guest_count IS NULL OR p_guest_count < 1 THEN
    RAISE EXCEPTION 'Invalid guest count';
  END IF;

  IF p_language IS NULL OR p_language NOT IN ('de', 'en') THEN
    RAISE EXCEPTION 'Invalid language';
  END IF;

  SELECT * INTO v_settings
  FROM public.booking_settings
  WHERE id = 'default';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Booking settings are unavailable';
  END IF;

  IF p_guest_count > v_settings.max_online_guests THEN
    RAISE EXCEPTION 'Guest count exceeds online reservation limit';
  END IF;

  v_start_local := p_starts_at AT TIME ZONE v_settings.time_zone;
  v_today := (now() AT TIME ZONE v_settings.time_zone)::date;
  v_max_date := (v_today + make_interval(months => v_settings.advance_booking_months))::date;
  v_weekday := extract(isodow FROM v_start_local::date)::smallint;
  v_start_minutes := extract(hour FROM v_start_local)::integer * 60
    + extract(minute FROM v_start_local)::integer;

  IF v_start_local::date < v_today OR v_start_local::date > v_max_date THEN
    RAISE EXCEPTION 'Date is outside the booking window';
  END IF;
  IF p_starts_at <= now() THEN
    RAISE EXCEPTION 'Reservation time is in the past';
  END IF;

  SELECT * INTO v_hours
  FROM public.opening_hours
  WHERE weekday = v_weekday;
  IF NOT FOUND OR v_hours.is_closed THEN
    RAISE EXCEPTION 'The café is closed on this date';
  END IF;

  SELECT * INTO v_exception
  FROM public.opening_exceptions
  WHERE exception_date = v_start_local::date;
  IF FOUND AND v_exception.is_closed THEN
    RAISE EXCEPTION 'The café is closed on this date';
  END IF;

  v_open_minutes := extract(hour FROM coalesce(v_exception.opens_at, v_hours.opens_at))::integer * 60
    + extract(minute FROM coalesce(v_exception.opens_at, v_hours.opens_at))::integer;
  v_close_minutes := extract(hour FROM coalesce(v_exception.closes_at, v_hours.closes_at))::integer * 60
    + extract(minute FROM coalesce(v_exception.closes_at, v_hours.closes_at))::integer;
  v_end := p_starts_at + make_interval(mins => v_settings.reservation_duration_minutes);

  IF v_start_minutes < v_open_minutes
     OR v_start_minutes + v_settings.reservation_duration_minutes > v_close_minutes
     OR v_start_minutes < extract(hour FROM v_settings.first_reservation_time)::integer * 60
       + extract(minute FROM v_settings.first_reservation_time)::integer
     OR v_start_minutes > extract(hour FROM v_settings.last_reservation_time)::integer * 60
       + extract(minute FROM v_settings.last_reservation_time)::integer
     OR mod(
       v_start_minutes - (extract(hour FROM v_settings.first_reservation_time)::integer * 60
         + extract(minute FROM v_settings.first_reservation_time)::integer),
       v_settings.booking_interval_minutes
     ) <> 0 THEN
    RAISE EXCEPTION 'Reservation time is not an available booking slot';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('altstadtliebe-reservation-capacity-v1', 0));

  WITH overlapping AS (
    SELECT r.starts_at, r.ends_at, r.guest_count
    FROM public.reservations r
    WHERE r.status IN ('pending', 'confirmed', 'arrived')
      AND r.starts_at < v_end
      AND r.ends_at > p_starts_at
  ), boundaries AS (
    SELECT p_starts_at AS instant
    UNION
    SELECT o.starts_at
    FROM overlapping o
    WHERE o.starts_at > p_starts_at
      AND o.starts_at < v_end
  ), loads AS (
    SELECT b.instant,
      coalesce(sum(o.guest_count) FILTER (
        WHERE o.starts_at <= b.instant AND o.ends_at > b.instant
      ), 0)::integer AS guests
    FROM boundaries b
    LEFT JOIN overlapping o ON true
    GROUP BY b.instant
  )
  SELECT coalesce(max(guests), 0)::integer
  INTO v_reserved_guests
  FROM loads;

  IF v_reserved_guests + p_guest_count > v_settings.total_reservable_capacity THEN
    RAISE EXCEPTION 'RESERVATION_FULL: simultaneous guest capacity reached';
  END IF;

  INSERT INTO public.reservations (
    customer_name, customer_email, guest_count, starts_at, ends_at,
    special_requests, language
  ) VALUES (
    btrim(p_customer_name), lower(btrim(p_customer_email)), p_guest_count,
    p_starts_at, v_end, nullif(btrim(p_special_requests), ''), p_language
  )
  RETURNING reservations.reservation_reference, reservations.starts_at,
    reservations.ends_at, reservations.guest_count
  INTO reservation_reference, starts_at, ends_at, guest_count;

  RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION public.create_reservation_atomic(text, text, integer, timestamptz, text, text)
  FROM public, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_reservation_atomic(text, text, integer, timestamptz, text, text)
  TO service_role;
