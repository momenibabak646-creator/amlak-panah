import 'dart:convert';
import 'dart:io';

import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'local_store.dart';

class AmlakSupabase {
  AmlakSupabase._();
  static final client = Supabase.instance.client;
  static const bucket = 'property-images';
  static const propertySelect = 'id,owner_id,title,property_type,deal_type,city,address,area,price,deposit,monthly_rent,bedrooms,description,features,status,created_at,phone,seller_name,document_type,building_age,parking,elevator,storage,latitude,longitude,transaction_type,neighborhood,file_code,updated_at,sold_at,expires_at,negotiable,assigned_to';
  static bool _syncing = false;
  static User? get currentUser => client.auth.currentUser;
  static String get uid => currentUser?.id ?? (throw const AuthException('ابتدا وارد حساب شوید.'));

  static Future<Map<String, dynamic>> profile() async =>
      await client.from('profiles').select().eq('id', uid).single();

  static Future<bool> isManager() async {
    final p = await profile();
    return p['role'] == 'manager' && p['is_active'] == true;
  }

  static String _canonical(dynamic value) {
    if (value is Map) {
      final keys = value.keys.map((key) => key.toString()).toList()..sort();
      return '{' + keys.map((key) => jsonEncode(key) + ':' + _canonical(value[key])).join(',') + '}';
    }
    if (value is List) {
      return '[' + value.map(_canonical).join(',') + ']';
    }
    return jsonEncode(value);
  }

  static bool _matchesBase(Map<String, dynamic> remote, Map<String, dynamic> base) {
    for (final key in base.keys) {
      if (_canonical(remote[key]) != _canonical(base[key])) return false;
    }
    return true;
  }

  static Future<Map<String, int>> syncStatus() => LocalStore.counts(uid);

  static Future<void> retryFailedSync() => LocalStore.retryFailed(uid);

  /// Flushes the durable outbox. Conflicting remote edits are preserved locally
  /// and marked for manual review; they are never silently overwritten.
  static Future<void> syncPending() async {
    if (_syncing || currentUser == null) return;
    _syncing = true;
    try {
      final userId = uid;
      final items = await LocalStore.pendingItems(userId);
      for (final item in items) {
        final table = item['table_name'].toString();
        final rowId = item['row_id'].toString();
        final operation = item['operation'].toString();
        if (!LocalStore.supportedTables.contains(table)) {
          await LocalStore.markFailure(userId, table, rowId, 'جدول پشتیبانی‌نشده');
          continue;
        }

        try {
          final remote = await client.from(table).select().eq('id', rowId).maybeSingle();
          final base = item['base_payload'] == null
              ? null
              : Map<String, dynamic>.from(item['base_payload'] as Map);

          if (operation == 'delete') {
            if (remote == null) {
              await LocalStore.markSyncedDelete(userId, table, rowId);
              continue;
            }
            if (base == null || !_matchesBase(
              Map<String, dynamic>.from(remote),
              base,
            )) {
              await LocalStore.markConflict(
                userId,
                table,
                rowId,
                'رکورد در سرور بعد از آخرین دریافت تغییر کرده است؛ حذف خودکار انجام نشد.',
              );
              continue;
            }
            await client.from(table).delete().eq('id', rowId);
            await LocalStore.markSyncedDelete(userId, table, rowId);
            continue;
          }

          final payload = Map<String, dynamic>.from(item['payload'] as Map);
          if (remote == null) {
            if (base != null) {
              await LocalStore.markConflict(
                userId,
                table,
                rowId,
                'رکورد قبلی در سرور پیدا نشد؛ برای جلوگیری از ایجاد نسخه تکراری، همگام‌سازی متوقف شد.',
              );
              continue;
            }
            final saved = Map<String, dynamic>.from(
              await client.from(table).insert(payload).select().single(),
            );
            await LocalStore.markSyncedUpsert(userId, table, rowId, saved);
            continue;
          }

          if (base == null || !_matchesBase(
            Map<String, dynamic>.from(remote),
            base,
          )) {
            await LocalStore.markConflict(
              userId,
              table,
              rowId,
              'رکورد در سرور تغییر کرده است؛ تغییر محلی نگه داشته شد و روی سرور نوشته نشد.',
            );
            continue;
          }

          payload.remove('id');
          payload.remove('owner_id');
          payload.remove('created_at');
          final saved = Map<String, dynamic>.from(
            await client.from(table).update(payload).eq('id', rowId).select().single(),
          );
          await LocalStore.markSyncedUpsert(userId, table, rowId, saved);
        } catch (error) {
          await LocalStore.markFailure(userId, table, rowId, error.toString());
          break;
        }
      }
    } finally {
      _syncing = false;
    }
  }

  static Future<List<Map<String, dynamic>>> list(
    String table, {
    String order = 'created_at',
  }) async {
    await syncPending();
    try {
      final rows = List<Map<String, dynamic>>.from(
        await client.from(table).select().order(order, ascending: false),
      );
      if (LocalStore.supportedTables.contains(table)) {
        await LocalStore.cacheRemoteRows(uid, table, rows);
        return LocalStore.overlayPendingRows(uid, table, rows);
      }
      return rows;
    } catch (_) {
      if (!LocalStore.supportedTables.contains(table)) rethrow;
      final cached = await LocalStore.readRows(uid, table);
      if (cached.isNotEmpty) return cached;
      rethrow;
    }
  }

  static Future<List<Map<String, dynamic>>> loadProperties() async {
    await syncPending();
    try {
      final rows = List<Map<String, dynamic>>.from(
        await client.from('properties').select(propertySelect).order('created_at', ascending: false),
      );
      final manager = await isManager();
      await LocalStore.cacheRemoteRows(uid, 'properties', rows, includeShared: manager);
      final visibleRows = await LocalStore.overlayPendingRows(uid, 'properties', rows);

      final notes = List<Map<String, dynamic>>.from(
        await client.from('property_private_notes').select('property_id,note'),
      );
      final noteByProperty = <String, Map<String, dynamic>>{
        for (final row in notes) row['property_id'].toString(): row,
      };
      final financeRows = manager
          ? List<Map<String, dynamic>>.from(
              await client.from('property_manager_financials')
                  .select('property_id,commission_amount,consultant_share'),
            )
          : <Map<String, dynamic>>[];
      final financeByProperty = <String, Map<String, dynamic>>{
        for (final row in financeRows) row['property_id'].toString(): row,
      };
      return visibleRows.map((row) {
        final id = row['id'].toString();
        final note = noteByProperty[id];
        final finance = financeByProperty[id];
        return <String, dynamic>{
          ...row,
          'private_note': note?['note'] ?? '',
          if (manager) ...{
            'commission_amount': finance?['commission_amount'],
            'consultant_share': finance?['consultant_share'],
          },
        };
      }).toList();
    } catch (_) {
      final cached = await LocalStore.readRows(uid, 'properties');
      if (cached.isNotEmpty) {
        return cached.map((row) => <String, dynamic>{...row, 'private_note': ''}).toList();
      }
      rethrow;
    }
  }

  static Future<List<Map<String, dynamic>>> loadCustomers() async => list('customers');
  static Future<List<Map<String, dynamic>>> loadFollowups() async =>
      list('followups', order: 'followup_date');

  // Profiles are intentionally never cached on the device.
  static Future<List<Map<String, dynamic>>> loadProfiles() async =>
      List<Map<String, dynamic>>.from(
        await client.from('profiles').select().order('created_at', ascending: false),
      );

  static Future<Map<String, dynamic>> saveRow(
    String table,
    Map<String, dynamic> values, {
    String? id,
  }) async {
    if (table != 'customers' && table != 'followups') {
      throw ArgumentError('ذخیره آفلاین برای این جدول فعال نیست.');
    }
    var manager = false;
    try {
      manager = await isManager();
    } catch (_) {
      manager = false;
    }

    final now = DateTime.now().toUtc().toIso8601String();
    final rowId = id ?? LocalStore.newUuid();
    Map<String, dynamic>? existing = id == null
        ? null
        : await LocalStore.getRow(uid, table, rowId);

    if (id != null && existing == null) {
      try {
        final remote = Map<String, dynamic>.from(
          await client.from(table).select().eq('id', rowId).single(),
        );
        if (remote['owner_id']?.toString() != uid && !manager) {
          throw const AuthException('ویرایش اطلاعات متعلق به مشاور دیگر مجاز نیست.');
        }
        await LocalStore.cacheRemoteRows(
          uid,
          table,
          <Map<String, dynamic>>[remote],
          includeShared: manager,
        );
        existing = remote;
      } catch (error) {
        if (error is AuthException) rethrow;
        throw StateError('برای ویرایش آفلاین، ابتدا رکورد متعلق به همین حساب را در حالت آنلاین بارگذاری کنید.');
      }
    }

    if (existing != null &&
        existing['owner_id']?.toString() != uid &&
        !manager) {
      throw const AuthException('ویرایش اطلاعات متعلق به مشاور دیگر مجاز نیست.');
    }

    final data = <String, dynamic>{
      ...values,
      'id': rowId,
      'owner_id': existing?['owner_id'] ?? uid,
      'created_at': existing?['created_at'] ?? now,
    };
    data.remove('_sync_state');
    await LocalStore.queueUpsert(uid, table, data);
    await syncPending();
    return await LocalStore.getRow(uid, table, rowId) ?? data;
  }

  static Future<void> deleteRow(String table, String id) async {
    final existing = await LocalStore.getRow(uid, table, id);
    if (existing == null) {
      throw StateError('برای حذف آفلاین، ابتدا فهرست را در حالت آنلاین بارگذاری کنید.');
    }
    var manager = false;
    try {
      manager = await isManager();
    } catch (_) {
      manager = false;
    }
    if (existing['owner_id']?.toString() != uid && !manager) {
      throw const AuthException('حذف آفلاین فقط برای فایل‌های متعلق به همین حساب مجاز است.');
    }
    await LocalStore.queueDelete(uid, table, id);
    await syncPending();
  }

  static Future<Map<String, dynamic>> saveProperty({
    String? id,
    required String title,
    required String kind,
    required String address,
    required String area,
    required String price,
    required String phone,
    String dealType = 'فروش',
    String city = 'گرگان',
    String neighborhood = '',
    String deposit = '',
    String monthlyRent = '',
    String bedrooms = '',
    String buildingAge = '',
    bool parking = false,
    bool elevator = false,
    bool storage = false,
    List<String> features = const [],
    String sellerName = '',
    String documentType = '',
    String description = '',
    String status = 'active',
    bool negotiable = false,
  }) async {
    num? n(String value) => num.tryParse(value.replaceAll(',', '').trim());
    final rowId = id ?? LocalStore.newUuid();
    var manager = false;
    try {
      manager = await isManager();
    } catch (_) {
      manager = false;
    }
    Map<String, dynamic>? existing = id == null
        ? null
        : await LocalStore.getRow(uid, 'properties', rowId);

    if (id != null && existing == null) {
      try {
        final remote = Map<String, dynamic>.from(
          await client.from('properties').select(propertySelect).eq('id', rowId).single(),
        );
        if (remote['owner_id']?.toString() != uid && !manager) {
          throw const AuthException('ویرایش فایل مشاور دیگر مجاز نیست.');
        }
        await LocalStore.cacheRemoteRows(
          uid,
          'properties',
          <Map<String, dynamic>>[remote],
          includeShared: manager,
        );
        existing = remote;
      } catch (error) {
        if (error is AuthException) rethrow;
        throw StateError('برای ویرایش آفلاین، ابتدا فایل را در حالت آنلاین بارگذاری کنید.');
      }
    }

    if (existing != null &&
        existing['owner_id']?.toString() != uid &&
        !manager) {
      throw const AuthException('ویرایش فایل مشاور دیگر مجاز نیست.');
    }

    final now = DateTime.now().toUtc().toIso8601String();
    final values = <String, dynamic>{
      'id': rowId,
      'owner_id': existing?['owner_id'] ?? uid,
      'assigned_to': existing?['assigned_to'] ?? uid,
      'created_at': existing?['created_at'] ?? now,
      'title': title,
      'property_type': kind,
      'deal_type': dealType,
      'transaction_type': dealType,
      'city': city,
      'address': address,
      'neighborhood': neighborhood,
      'area': n(area),
      'price': n(price),
      'deposit': n(deposit),
      'monthly_rent': n(monthlyRent),
      'bedrooms': int.tryParse(bedrooms),
      'building_age': int.tryParse(buildingAge),
      'parking': parking,
      'elevator': elevator,
      'storage': storage,
      'features': features,
      'phone': phone,
      'seller_name': sellerName,
      'document_type': documentType,
      'description': description,
      'status': status,
      'negotiable': negotiable,
      'updated_at': now,
    };

    await LocalStore.queueUpsert(uid, 'properties', values);
    await syncPending();
    return await LocalStore.getRow(uid, 'properties', rowId) ?? values;
  }

  static Future<String> uploadImage(String propertyId, XFile image) async {
    try {
      final ext = image.name.contains('.') ? image.name.split('.').last : 'jpg';
      final remotePath = uid + '/' + propertyId + '/' +
          DateTime.now().microsecondsSinceEpoch.toString() + '.' + ext;
      await client.storage.from(bucket).upload(remotePath, File(image.path));
      await client.from('property_images').insert({
        'property_id': propertyId,
        'image_url': remotePath,
      });
      return remotePath;
    } catch (_) {
      throw Exception('اطلاعات ملک ذخیره شد، اما بارگذاری تصویر به اینترنت نیاز دارد. تصویر را پس از اتصال دوباره اضافه کنید.');
    }
  }

  static Future<String> createSignedImageUrl(String path) =>
      client.storage.from(bucket).createSignedUrl(path, 604800);

  static Future<List<Map<String, dynamic>>> loadPropertyImages(String propertyId) async {
    final rows = List<Map<String, dynamic>>.from(
      await client.from('property_images').select().eq('property_id', propertyId).order('created_at'),
    );
    final output = <Map<String, dynamic>>[];
    for (final row in rows) {
      final path = (row['image_url'] ?? row['storage_path'])?.toString() ?? '';
      if (path.isEmpty) continue;
      try {
        row['signed_url'] = await createSignedImageUrl(path);
        output.add(row);
      } catch (_) {}
    }
    return output;
  }

  static Future<void> deletePropertyImage(String imageId, String path) async {
    await client.storage.from(bucket).remove([path]);
    await client.from('property_images').delete().eq('id', imageId);
  }

  static Future<Map<String, dynamic>> loadPrivateData(String propertyId) async {
    final row = await client.from('property_private_notes')
        .select('note').eq('property_id', propertyId).maybeSingle();
    return {'private_note': row?['note']?.toString() ?? ''};
  }

  static Future<String> loadPrivateNote(String propertyId) async =>
      (await loadPrivateData(propertyId))['private_note']?.toString() ?? '';

  static Future<void> savePrivateNote(String propertyId, String note) async {
    await client.from('property_private_notes').upsert({
      'property_id': propertyId,
      'note': note,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  static Future<Map<String, dynamic>> loadManagerFinancials(String propertyId) async {
    final row = await client.from('property_manager_financials')
        .select('commission_amount,consultant_share')
        .eq('property_id', propertyId).maybeSingle();
    return {
      'commission_amount': row?['commission_amount'],
      'consultant_share': row?['consultant_share'],
    };
  }

  static Future<void> saveManagerFinancials(
    String propertyId, {
    required String commissionAmount,
    required String consultantShare,
  }) async {
    final profileRow = await profile();
    if (profileRow['role'] != 'manager' || profileRow['is_active'] != true) {
      throw const AuthException('ثبت اطلاعات مالی فقط برای مدیر فعال مجاز است.');
    }
    num? parse(String value) => num.tryParse(value.replaceAll(',', '').trim());
    await client.from('property_manager_financials').upsert({
      'property_id': propertyId,
      'commission_amount': parse(commissionAmount),
      'consultant_share': parse(consultantShare),
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  static Future<void> setCanViewOtherProperties(String consultantId, bool value) async {
    await client.from('profiles').update({
      'can_view_other_properties': value,
    }).eq('id', consultantId);
  }

  static Future<void> setConsultantActive(String consultantId, bool value) async {
    await client.from('profiles').update({
      'is_active': value,
    }).eq('id', consultantId);
  }

  static Future<List<Map<String, dynamic>>> loadPropertyAccess(String propertyId) async =>
      List<Map<String, dynamic>>.from(
        await client.from('property_access').select().eq('property_id', propertyId),
      );

  static Future<void> grantProperty(String propertyId, String userId) async {
    await client.from('property_access').insert({
      'property_id': propertyId,
      'user_id': userId,
      'granted_by': uid,
    });
  }

  static Future<void> revokeProperty(String propertyId, String userId) async {
    await client.from('property_access').delete()
        .eq('property_id', propertyId).eq('user_id', userId);
  }
}
