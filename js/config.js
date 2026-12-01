// Supabase project settings. Both values are public by design: the publishable
// key only allows what the database's row level security permits.
window.RBA_CONFIG = {
  supabaseUrl: "https://cmolzvodpvktkjgrfrtt.supabase.co",
  supabaseAnonKey: "sb_publishable_2AvUWy3rpblb4qEOgNutVw_4Gfx197l",
  // Paddle Billing for the Pro Partner Pack subscription. Client-side tokens are
  // public by design (they can only open checkout). Preview deploys
  // (*.rbaudiocrafts.pages.dev) use the sandbox; the live site uses the live account.
  // An empty clientToken or priceId hides the subscription box. priceIdTrial is the same
  // $4.99/month price with a 14-day trial (card required); accounts that have had a
  // subscription before get priceId (no trial). Empty priceIdTrial = no trial offered.
  paddle: /\.rbaudiocrafts\.pages\.dev$/.test(location.hostname) ? {
    environment: "sandbox",
    clientToken: "test_038efef6407aa4186ff3d409024",
    priceId: "pri_01m8m7vr7v1n4qg16x9enyhyvw",
    priceIdTrial: "pri_01m8sbfmfga4pp7r6hf1wrk3da"
  } : {
    environment: "production",
    clientToken: "",
    priceId: "",
    priceIdTrial: ""
  }
};
