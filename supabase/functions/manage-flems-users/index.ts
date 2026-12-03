import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const APP_URL = "https://guystamandwa-ops.github.io/flems-center-wedding-planner/";
const corsHeaders = {
  "Access-Control-Allow-Origin": "https://guystamandwa-ops.github.io",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json; charset=utf-8",
};

function reply(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: corsHeaders });
}

async function readJson(response: Response): Promise<any> {
  const body = await response.text();
  let parsed: any = {};
  try { parsed = body ? JSON.parse(body) : {}; } catch { parsed = { message: body }; }
  if (!response.ok) {
    const message = parsed.msg || parsed.message || parsed.error_description || parsed.error || response.statusText;
    throw new Error(String(message));
  }
  return parsed;
}

Deno.serve(async (request: Request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (request.method !== "POST") return reply({ error: "Méthode non autorisée." }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
  const incomingApiKey = request.headers.get("apikey") ?? "";
  const authorization = request.headers.get("Authorization") ?? "";
  let serviceKey = "";
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
    serviceKey = keys.default ?? "";
  } catch { serviceKey = ""; }
  if (!supabaseUrl || !incomingApiKey || !authorization || !serviceKey) {
    return reply({ error: "Configuration du service indisponible." }, 503);
  }

  // Vérifier l'identité de la personne connectée avec son propre jeton.
  let caller: any;
  try {
    caller = await readJson(await fetch(`${supabaseUrl}/auth/v1/user`, {
      headers: { apikey: incomingApiKey, Authorization: authorization },
    }));
  } catch {
    return reply({ error: "Connexion invalide ou expirée. Reconnecte-toi." }, 401);
  }
  if (!caller?.id) return reply({ error: "Connexion requise." }, 401);

  const adminHeaders = { apikey: serviceKey, "Content-Type": "application/json" };
  const legacyServiceRoleJwt = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  async function authAdminFetch(path: string, init: RequestInit = {}): Promise<any> {
    if (!legacyServiceRoleJwt) throw new Error("Service Auth Admin non configuré.");
    return await readJson(await fetch(`${supabaseUrl}${path}`, {
      ...init,
      headers: { apikey: serviceKey, Authorization: `Bearer ${legacyServiceRoleJwt}`, "Content-Type": "application/json", ...(init.headers as Record<string, string> ?? {}) },
    }));
  }
  async function adminFetch(path: string, init: RequestInit = {}): Promise<any> {
    return await readJson(await fetch(`${supabaseUrl}${path}`, {
      ...init,
      headers: { ...adminHeaders, ...(init.headers as Record<string, string> ?? {}) },
    }));
  }

  // Seul le propriétaire Flems Center peut gérer les comptes.
  let profiles: any[];
  try {
    profiles = await adminFetch(`/rest/v1/profiles?id=eq.${encodeURIComponent(caller.id)}&select=role,full_name&limit=1`);
  } catch {
    return reply({ error: "Vérification du profil impossible." }, 503);
  }
  if (!Array.isArray(profiles) || profiles[0]?.role !== "owner") {
    return reply({ error: "Cette action est réservée à l’administrateur Flems Center." }, 403);
  }

  let body: any;
  try { body = await request.json(); } catch { return reply({ error: "Données invalides." }, 400); }
  const action = String(body?.action ?? "");

  if (action === "create_event_password") {
    const coupleId = String(body?.couple_id ?? "").trim();
    if (!/^[0-9a-f-]{36}$/i.test(coupleId)) return reply({ error: "Mariage invalide." }, 400);
    const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
    const random = crypto.getRandomValues(new Uint8Array(14));
    const eventPassword = Array.from(random, b => alphabet[b % alphabet.length]).join("");
    try {
      await readJson(await fetch(`${supabaseUrl}/rest/v1/rpc/set_event_password`, {
        method: "POST",
        headers: { apikey: incomingApiKey, Authorization: authorization, "Content-Type": "application/json" },
        body: JSON.stringify({ p_couple_id: coupleId, p_password: eventPassword }),
      }));
      return reply({ ok: true, event_password: eventPassword, message: "Mot de passe du mariage créé." });
    } catch (error) {
      return reply({ error: "Création du mot de passe impossible : " + String(error) }, 400);
    }
  }

  if (action === "invite_client_phone") {
    const coupleId = String(body?.couple_id ?? "").trim();
    const fullName = String(body?.full_name ?? "").trim();
    const phone = String(body?.phone ?? "").replace(/[\\s().-]/g, "");
    if (!/^[0-9a-f-]{36}$/i.test(coupleId)) return reply({ error: "Choisis le mariage à associer." }, 400);
    if (fullName.length < 2 || fullName.length > 100) return reply({ error: "Le nom doit contenir entre 2 et 100 caractères." }, 400);
    if (!/^\\+[1-9]\\d{7,14}$/.test(phone)) return reply({ error: "Le numéro doit être au format international, par exemple +243XXXXXXXXX." }, 400);
    try {
      const couples = await adminFetch(`/rest/v1/couples?id=eq.${encodeURIComponent(coupleId)}&select=id,client_user_id&limit=1`);
      if (!Array.isArray(couples) || !couples.length) return reply({ error: "Mariage introuvable." }, 404);
      if (couples[0].client_user_id) return reply({ error: "Un compte client est déjà associé à ce mariage." }, 409);
      const temporaryPassword = Array.from(crypto.getRandomValues(new Uint8Array(12)), b => b.toString(16).padStart(2, "0")).join("");
      const created = await authAdminFetch("/auth/v1/admin/users", {
        method: "POST",
        body: JSON.stringify({ phone, password: temporaryPassword, phone_confirm: true, user_metadata: { full_name: fullName } }),
      });
      const userId = created?.id ?? created?.user?.id;
      if (!userId) return reply({ error: "Supabase n’a pas retourné l’identifiant du compte client." }, 502);
      await adminFetch(`/rest/v1/profiles?id=eq.${encodeURIComponent(userId)}`, {
        method: "PATCH", headers: { Prefer: "return=minimal" },
        body: JSON.stringify({ full_name: fullName, role: "client" }),
      });
      await adminFetch(`/rest/v1/couples?id=eq.${encodeURIComponent(coupleId)}`, {
        method: "PATCH", headers: { Prefer: "return=minimal" },
        body: JSON.stringify({ client_user_id: userId, phone, email: null }),
      });
      return reply({ ok: true, temporary_password: temporaryPassword, user_id: userId, message: "Compte client créé et associé au mariage." });
    } catch (error) {
      return reply({ error: "Création du compte client impossible : " + String(error) }, 400);
    }
  }

  if (action === "list_clients") {
    try {
      const couples = await adminFetch("/rest/v1/couples?select=id,client_user_id,couple_name,wedding_date,phone,email,venue&order=created_at.desc");
      const clients = [];
      for (const couple of Array.isArray(couples) ? couples : []) {
        const userId = String(couple.client_user_id ?? "");
        if (!userId) {
          clients.push({ user_id: null, couple_id: couple.id, full_name: couple.couple_name, email: couple.email ?? "", phone: couple.phone ?? "", couple_name: couple.couple_name, wedding_date: couple.wedding_date, venue: couple.venue, has_account: false, access_active: false });
          continue;
        }
        const profiles = await adminFetch("/rest/v1/profiles?id=eq." + encodeURIComponent(userId) + "&select=id,full_name,role&limit=1");
        if (!Array.isArray(profiles) || profiles[0]?.role !== "client") continue;
        const authResult = await authAdminFetch("/auth/v1/admin/users/" + encodeURIComponent(userId));
        const authUser = authResult?.user ?? authResult;
        const bannedUntil = authUser?.banned_until ? Date.parse(authUser.banned_until) : 0;
        clients.push({ user_id: userId, couple_id: couple.id, full_name: profiles[0].full_name ?? couple.couple_name, email: authUser?.email ?? couple.email ?? "", phone: couple.phone ?? "", couple_name: couple.couple_name, wedding_date: couple.wedding_date, venue: couple.venue, has_account: true, access_active: !(bannedUntil && bannedUntil > Date.now()) });
      }
      return reply({ ok: true, clients });
    } catch (error) {
      return reply({ error: "Chargement des fiches clients impossible : " + String(error) }, 500);
    }
  }

  if (action === "update_client") {
    const userId = String(body?.user_id ?? "");
    const coupleId = String(body?.couple_id ?? "");
    const fullName = String(body?.full_name ?? "").trim();
    const email = String(body?.email ?? "").trim().toLowerCase();
    const phone = String(body?.phone ?? "").trim();
    const coupleName = String(body?.couple_name ?? "").trim();
    const weddingDate = String(body?.wedding_date ?? "").trim();
    const venue = String(body?.venue ?? "").trim();
    if (!/^[0-9a-f-]{36}$/i.test(userId) || !/^[0-9a-f-]{36}$/i.test(coupleId)) return reply({ error: "Fiche client invalide." }, 400);
    if (fullName.length < 2 || fullName.length > 100 || coupleName.length < 2 || coupleName.length > 150) return reply({ error: "Le nom du client et le nom du couple sont obligatoires." }, 400);
    if (email && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return reply({ error: "Adresse e-mail invalide." }, 400);
    if (weddingDate && !/^\d{4}-\d{2}-\d{2}$/.test(weddingDate)) return reply({ error: "Date du mariage invalide." }, 400);
    try {
      const couples = await adminFetch(`/rest/v1/couples?id=eq.${encodeURIComponent(coupleId)}&client_user_id=eq.${encodeURIComponent(userId)}&select=id&limit=1`);
      if (!Array.isArray(couples) || !couples.length) return reply({ error: "Ce client n’est pas associé à ce mariage." }, 404);
      await adminFetch(`/rest/v1/couples?id=eq.${encodeURIComponent(coupleId)}`, {
        method: "PATCH", headers: { Prefer: "return=minimal" },
        body: JSON.stringify({ couple_name: coupleName, wedding_date: weddingDate || null, phone: phone || null, email: email || null, venue: venue || null }),
      });
      await adminFetch(`/rest/v1/profiles?id=eq.${encodeURIComponent(userId)}&role=eq.client`, {
        method: "PATCH", headers: { Prefer: "return=minimal" }, body: JSON.stringify({ full_name: fullName }),
      });
      if (email) {
        await authAdminFetch(`/auth/v1/admin/users/${encodeURIComponent(userId)}`, {
          method: "PUT", body: JSON.stringify({ email, email_confirm: true }),
        });
      }
      return reply({ ok: true, message: "Fiche client mise à jour." });
    } catch (error) {
      return reply({ error: "Modification de la fiche impossible : " + String(error) }, 500);
    }
  }

  if (action === "set_client_access") {
    const userId = String(body?.user_id ?? "");
    const enabled = body?.enabled === true;
    if (!/^[0-9a-f-]{36}$/i.test(userId)) return reply({ error: "Compte client invalide." }, 400);
    try {
      const profiles = await adminFetch(`/rest/v1/profiles?id=eq.${encodeURIComponent(userId)}&select=id,role&limit=1`);
      if (!Array.isArray(profiles) || profiles[0]?.role !== "client") return reply({ error: "Compte client introuvable." }, 404);
      await authAdminFetch(`/auth/v1/admin/users/${encodeURIComponent(userId)}`, {
        method: "PUT", body: JSON.stringify({ ban_duration: enabled ? "none" : "876000h" }),
      });
      return reply({
        ok: true,
        message: enabled ? "Accès client réactivé." : "Accès client désactivé. Les sessions déjà ouvertes peuvent rester utilisables jusqu’à l’expiration de leur jeton (généralement une heure).",
      });
    } catch (error) {
      return reply({ error: "Modification de l’accès impossible : " + String(error) }, 500);
    }
  }

  if (action === "delete_client") {
    const userId = String(body?.user_id ?? "");
    const coupleId = String(body?.couple_id ?? "");
    if (!/^[0-9a-f-]{36}$/i.test(userId) || !/^[0-9a-f-]{36}$/i.test(coupleId)) {
      return reply({ error: "Compte client ou mariage invalide." }, 400);
    }
    try {
      const profiles = await adminFetch(`/rest/v1/profiles?id=eq.${encodeURIComponent(userId)}&select=id,role&limit=1`);
      if (!Array.isArray(profiles) || profiles[0]?.role !== "client") {
        return reply({ error: "Compte client introuvable." }, 404);
      }
      const couples = await adminFetch(`/rest/v1/couples?id=eq.${encodeURIComponent(coupleId)}&client_user_id=eq.${encodeURIComponent(userId)}&select=id&limit=1`);
      if (!Array.isArray(couples) || !couples.length) {
        return reply({ error: "Ce compte client n’est pas associé à ce mariage." }, 404);
      }
      // Détacher d'abord le compte, sans supprimer les données du mariage.
      await adminFetch(`/rest/v1/couples?id=eq.${encodeURIComponent(coupleId)}&client_user_id=eq.${encodeURIComponent(userId)}`, {
        method: "PATCH", headers: { Prefer: "return=minimal" },
        body: JSON.stringify({ client_user_id: null }),
      });
      try {
        await authAdminFetch(`/auth/v1/admin/users/${encodeURIComponent(userId)}`, { method: "DELETE" });
      } catch (deleteError) {
        // Si la suppression Auth échoue, restaurer le rattachement initial.
        await adminFetch(`/rest/v1/couples?id=eq.${encodeURIComponent(coupleId)}`, {
          method: "PATCH", headers: { Prefer: "return=minimal" },
          body: JSON.stringify({ client_user_id: userId }),
        });
        throw deleteError;
      }
      // Nettoyer le profil si aucun déclencheur ne l'a déjà supprimé.
      await adminFetch(`/rest/v1/profiles?id=eq.${encodeURIComponent(userId)}&role=eq.client`, {
        method: "DELETE", headers: { Prefer: "return=minimal" },
      });
      return reply({ ok: true, message: "Compte client supprimé. Le dossier du mariage et ses données sont conservés." });
    } catch (error) {
      return reply({ error: "Suppression du compte client impossible : " + String(error) }, 500);
    }
  }

  if (action === "list_employees") {
    try {
      const employees = await adminFetch("/rest/v1/profiles?select=id,full_name&role=eq.employee&order=full_name.asc");
      return reply({ ok: true, employees: Array.isArray(employees) ? employees : [] });
    } catch (error) {
      return reply({ error: String(error) }, 500);
    }
  }

  if (action !== "invite_client" && action !== "invite_employee") {
    return reply({ error: "Action inconnue." }, 400);
  }

  const email = String(body?.email ?? "").trim().toLowerCase();
  const fullName = String(body?.full_name ?? "").trim();
  const coupleId = String(body?.couple_id ?? "").trim();
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return reply({ error: "Adresse e-mail invalide." }, 400);
  if (fullName.length < 2 || fullName.length > 100) return reply({ error: "Le nom doit contenir entre 2 et 100 caractères." }, 400);
  if (action === "invite_client" && !/^[0-9a-f-]{36}$/i.test(coupleId)) return reply({ error: "Choisis le mariage à associer à ce client." }, 400);

  if (action === "invite_client") {
    try {
      const couples = await adminFetch(`/rest/v1/couples?id=eq.${encodeURIComponent(coupleId)}&select=id,client_user_id&limit=1`);
      if (!Array.isArray(couples) || !couples.length) return reply({ error: "Mariage introuvable." }, 404);
      if (couples[0].client_user_id) return reply({ error: "Un compte client est déjà associé à ce mariage." }, 409);
    } catch (error) {
      return reply({ error: "Vérification du mariage impossible : " + String(error) }, 500);
    }
  }

  // L'invitation est envoyée par Supabase Auth. Le lien revient vers l'application officielle.
  let invited: any;
  if (!legacyServiceRoleJwt) {
    return reply({ error: "Le service d’invitation administrateur n’est pas configuré." }, 503);
  }
  try {
    // L’API Auth Admin exige un JWT service_role dans Authorization.
    // La clé secrète moderne reste dans apikey pour les appels Data API.
    invited = await readJson(await fetch(
      `${supabaseUrl}/auth/v1/invite?redirect_to=${encodeURIComponent(APP_URL)}`,
      {
        method: "POST",
        headers: {
          apikey: serviceKey,
          Authorization: `Bearer ${legacyServiceRoleJwt}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ email, data: { full_name: fullName } }),
      },
    ));
  } catch (error) {
    return reply({ error: "Invitation non envoyée : " + String(error) }, 400);
  }
  const invitedUserId = invited?.id ?? invited?.user?.id;
  if (!invitedUserId) return reply({ error: "Supabase n’a pas retourné l’identifiant du compte invité." }, 502);

  try {
    await adminFetch(`/rest/v1/profiles?id=eq.${encodeURIComponent(invitedUserId)}`, {
      method: "PATCH",
      headers: { Prefer: "return=minimal" },
      body: JSON.stringify({ full_name: fullName, role: action === "invite_client" ? "client" : "employee" }),
    });
    if (action === "invite_client") {
      await adminFetch(`/rest/v1/couples?id=eq.${encodeURIComponent(coupleId)}`, {
        method: "PATCH",
        headers: { Prefer: "return=minimal" },
        body: JSON.stringify({ client_user_id: invitedUserId }),
      });
    }
  } catch (error) {
    return reply({
      error: "Le compte a été invité, mais son rattachement n’a pas été terminé. Contacte l’administrateur avant de renvoyer une invitation.",
      account_created: true,
      details: String(error),
    }, 500);
  }

  return reply({
    ok: true,
    message: action === "invite_client"
      ? "Invitation envoyée. Le compte client est associé au mariage."
      : "Invitation envoyée. Le compte employé est prêt à recevoir des tâches.",
    user_id: invitedUserId,
  });
});
