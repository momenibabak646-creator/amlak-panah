import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:amlak_panah/local_store.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('panah_offline_test_');
    await LocalStore.initialize(databasePath: path.join(temp.path, 'test.db'));
    await LocalStore.clearForTesting();
  });

  tearDown(() async {
    await LocalStore.close();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('new offline record is durable and queued', () async {
    final row = <String, dynamic>{
      'id': LocalStore.newUuid(),
      'owner_id': 'user-a',
      'full_name': 'مشتری آزمایشی',
      'created_at': DateTime.utc(2026, 12, 1).toIso8601String(),
    };
    await LocalStore.queueUpsert('user-a', 'customers', row);

    final restored = await LocalStore.readRows('user-a', 'customers');
    final counts = await LocalStore.counts('user-a');

    expect(restored.single['full_name'], 'مشتری آزمایشی');
    expect(restored.single['_sync_state'], 'pending');
    expect(counts['pending'], 1);
  });

  test('remote refresh never overwrites a pending local edit', () async {
    final id = LocalStore.newUuid();
    final base = <String, dynamic>{
      'id': id,
      'owner_id': 'user-a',
      'full_name': 'نام اولیه',
      'created_at': '2026-12-01T08:00:00Z',
    };
    await LocalStore.cacheRemoteRows('user-a', 'customers', [base]);
    await LocalStore.queueUpsert('user-a', 'customers', {
      ...base,
      'full_name': 'نام ویرایش‌شده آفلاین',
    });
    await LocalStore.cacheRemoteRows('user-a', 'customers', [
      {...base, 'full_name': 'نسخه سرور'},
    ]);

    final visible = await LocalStore.overlayPendingRows(
      'user-a',
      'customers',
      [{...base, 'full_name': 'نسخه سرور'}],
    );

    expect(visible.single['full_name'], 'نام ویرایش‌شده آفلاین');
    expect(visible.single['_sync_state'], 'pending');
  });

  test('deleting a record created only offline cancels its insert', () async {
    final row = <String, dynamic>{
      'id': LocalStore.newUuid(),
      'owner_id': 'user-a',
      'full_name': 'مشتری موقت',
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    await LocalStore.queueUpsert('user-a', 'customers', row);
    await LocalStore.queueDelete('user-a', 'customers', row['id'].toString());

    expect(await LocalStore.readRows('user-a', 'customers'), isEmpty);
    expect((await LocalStore.counts('user-a'))['pending'], 0);
  });

  test('remote delete is queued and hidden from the local list', () async {
    final row = <String, dynamic>{
      'id': LocalStore.newUuid(),
      'owner_id': 'user-a',
      'full_name': 'مشتری موجود',
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    await LocalStore.cacheRemoteRows('user-a', 'customers', [row]);
    await LocalStore.queueDelete('user-a', 'customers', row['id'].toString());

    expect(await LocalStore.readRows('user-a', 'customers'), isEmpty);
    expect((await LocalStore.counts('user-a'))['pending'], 1);
    expect(
      await LocalStore.overlayPendingRows('user-a', 'customers', [row]),
      isEmpty,
    );
  });

  test('conflicts remain separate and are not retried automatically', () async {
    final row = <String, dynamic>{
      'id': LocalStore.newUuid(),
      'owner_id': 'user-a',
      'full_name': 'تعارض آزمایشی',
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    await LocalStore.queueUpsert('user-a', 'customers', row);
    await LocalStore.markConflict(
      'user-a',
      'customers',
      row['id'].toString(),
      'تغییر هم‌زمان',
    );

    final counts = await LocalStore.counts('user-a');
    expect(counts['conflict'], 1);
    expect(await LocalStore.pendingItems('user-a'), isEmpty);
    expect((await LocalStore.readRows('user-a', 'customers')).single['_sync_state'], 'conflict');
  });

  test('local data is isolated by authenticated user id', () async {
    final row = <String, dynamic>{
      'id': LocalStore.newUuid(),
      'owner_id': 'user-a',
      'full_name': 'فقط برای کاربر الف',
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    await LocalStore.queueUpsert('user-a', 'customers', row);

    expect(await LocalStore.readRows('user-b', 'customers'), isEmpty);
  });

  test('manager shared rows are never exposed by offline fallback', () async {
    final own = <String, dynamic>{
      'id': LocalStore.newUuid(),
      'owner_id': 'manager-a',
      'title': 'فایل خود مدیر',
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    final shared = <String, dynamic>{
      'id': LocalStore.newUuid(),
      'owner_id': 'consultant-b',
      'title': 'فایل مشاور',
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    await LocalStore.cacheRemoteRows(
      'manager-a',
      'properties',
      [own, shared],
      includeShared: true,
    );

    final offlineRows = await LocalStore.readRows('manager-a', 'properties');
    expect(offlineRows.map((row) => row['id']), [own['id']]);
  });

}
