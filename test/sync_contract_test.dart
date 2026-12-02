import 'package:flutter_test/flutter_test.dart';
import 'package:amlak_panah/sync_contract.dart';

void main() {
  test('property sync never selects manager-only legacy columns', () {
    final columns = syncSelectColumns('properties');
    expect(columns, contains('title'));
    expect(columns, contains('owner_id'));
    expect(columns, isNot(contains('commission_amount')));
    expect(columns, isNot(contains('consultant_share')));
    expect(columns, isNot(contains('private_note')));
  });

  test('property update omits protected identity and assignment columns', () {
    final update = buildSyncUpdatePayload('properties', {
      'id': 'property-1',
      'owner_id': 'consultant-1',
      'assigned_to': 'consultant-1',
      'created_at': '2026-12-01T00:00:00Z',
      'title': 'آپارتمان آزمایشی',
      'price': 4500000000,
    });

    expect(update, {
      'title': 'آپارتمان آزمایشی',
      'price': 4500000000,
    });
  });

  test('customer update keeps its ordinary editable fields', () {
    final update = buildSyncUpdatePayload('customers', {
      'id': 'customer-1',
      'owner_id': 'consultant-1',
      'created_at': '2026-12-01T00:00:00Z',
      'full_name': 'مشتری آزمایشی',
      'phone': '09120000000',
    });

    expect(update, {
      'full_name': 'مشتری آزمایشی',
      'phone': '09120000000',
    });
  });
}
