import type { FindingItem, FindingType } from '../types/kys';

// Bulgu türlerinin tek tanımı: hangi ekran hangi türü "çelişki", hangisini "açık nokta" sayar,
// ekranda hangi adla görünür. Sayımlar ve etiketler buradan okunur; ayrı ayrı kopyalanmaz.

export const CONFLICT_TYPES: readonly FindingType[] = ['CAKISMA', 'YETKI_ASIMI', 'BELIRSIZLIK'];
export const GAP_TYPES: readonly FindingType[] = ['BOSLUK', 'EKSIK_ONAY', 'GUNCELLIK', 'UYGUNSUZLUK'];

export const FINDING_TYPE_LABEL: Record<FindingType, string> = {
  CAKISMA: 'Kural Çakışması',
  YETKI_ASIMI: 'Yetki Aşımı / Karar Uyumsuzluğu',
  BELIRSIZLIK: 'Belirsizlik / Tutarsız Eşik',
  BOSLUK: 'Süreç / Rol Boşluğu',
  EKSIK_ONAY: 'Eksik Onaycı / Adım',
  GUNCELLIK: 'İptal Forma / Dokümana Atıf',
  UYGUNSUZLUK: 'Standart / KYS Uyumsuzluğu',
};

export const isConflictFinding = (f: Pick<FindingItem, 'finding_type'>): boolean =>
  CONFLICT_TYPES.includes(f.finding_type);

export const isGapFinding = (f: Pick<FindingItem, 'finding_type'>): boolean =>
  GAP_TYPES.includes(f.finding_type);

export const findingTypeLabel = (t: FindingType | string): string =>
  FINDING_TYPE_LABEL[t as FindingType] ?? 'Uyumsuzluk';

/**
 * Bulgu bu dokümana ait mi? İki doküman arasındaki çelişkide ilk kanıtın dokümanı ana doküman olur;
 * ikinci doküman da kanıt listesinde ya da başlık/açıklamada geçtiği için aynı kuralla eşleşir.
 * Liste sayımı ile doküman sayfası bu tek kuralı kullanır.
 */
export const findingBelongsToDoc = (f: FindingItem, code: string): boolean =>
  f.document_code === code ||
  (f.evidence ?? []).some((e) => e?.doc_code === code) ||
  (f.description?.includes(code) ?? false) ||
  (f.title?.includes(code) ?? false);
