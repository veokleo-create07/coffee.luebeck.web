import { NextResponse } from "next/server";
import { BOOKING_CONFIG } from "@/lib/booking-config";
import { getAvailability } from "@/lib/supabase/reservation-engine";

export async function GET(request: Request) {
  const { searchParams } = new URL(request.url);
  const date = searchParams.get("date") ?? "";
  const guests = Number(searchParams.get("guests") ?? "2");

  if (!Number.isInteger(guests) || guests < BOOKING_CONFIG.minGuests || guests > BOOKING_CONFIG.maxGuests) {
    return NextResponse.json({ error: "Invalid guest count." }, { status: 400 });
  }

  try {
    return NextResponse.json(await getAvailability(date, guests), { headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    console.error("Availability lookup failed", error);
    const message = error instanceof Error ? error.message : "";
    const code = /Missing SUPABASE/.test(message)
      ? "missing_server_credentials"
      : /permission denied/i.test(message)
        ? "permission_denied"
        : /does not exist|relation/i.test(message)
          ? "missing_database_table"
          : "supabase_read_failed";
    return NextResponse.json({ error: "Availability lookup failed.", code }, { status: 500 });
  }
}

