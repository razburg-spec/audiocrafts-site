// Supabase project settings. Both values are public by design: the publishable
// key only allows what the database's row level security permits.
window.RBA_CONFIG = {
  supabaseUrl: "https://cmolzvodpvktkjgrfrtt.supabase.co",
  supabaseAnonKey: "sb_publishable_2AvUWy3rpblb4qEOgNutVw_4Gfx197l",
  // Paddle Billing for the Pro Partner Pack subscription. Client-side tokens are
  // public by design (they can only open checkout). Preview deploys
  // (*.rbaudiocrafts.pages.dev) use the sandbox; the live site uses the live account.
  // An empty clientToken or priceId hides the subscription box.
  paddle: /\.rbaudiocrafts\.pages\.dev$/.test(location.hostname) ? {
    environment: "sandbox",
    clientToken: "",
    priceId: ""
  } : {
    environment: "production",
    clientToken: "",
    priceId: ""
  }
};
