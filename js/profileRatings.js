import { supabase } from './supabaseClient.js';

export async function profileRatingCount(profileId) {
  const { data, error } = await supabase.rpc('profile_rater_count', { p_profile_id: profileId });
  if (error || data == null) return '';
  const count = Number(data);
  return count === 1 ? ' · 1 persona calificó' : ` · ${count} personas calificaron`;
}
