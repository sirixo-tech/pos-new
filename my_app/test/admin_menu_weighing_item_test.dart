import 'package:flutter_test/flutter_test.dart';
import 'package:my_app/models/admin_models.dart';
import 'package:my_app/models/pos_models.dart';

void main() {
  test('admin menu keeps PLU when the list payload includes sold_by', () {
    final item = AdminMenuItem.fromJson({
      'id': 7,
      'name': 'Blue Crab (1Kg)',
      'price': 1135,
      'is_available': true,
      'sold_by': 'weight',
      'plu_code': '24',
      'min_weight': 0.05,
      'max_weight': 25,
    });
    expect(item.weighingKnown, isTrue);
    expect(item.soldBy, 'weight');
    expect(item.pluCode, '24');
    expect(item.minWeight, 0.05);
  });

  test('admin menu fills PLU from the POS catalog when the list omits it', () {
    final listed = AdminMenuItem.fromJson({
      'id': 7,
      'name': 'Blue Crab (1Kg)',
      'price': 1135,
      'is_available': true,
    });
    final catalog = MenuItem(
      id: 7,
      name: 'Blue Crab (1Kg)',
      price: 1135,
      soldBy: 'weight',
      pluCode: '24',
      minWeight: 0.05,
      maxWeight: 25,
      variants: const [],
      modifiers: const [],
    );
    final shown = listed.withCatalogWeighing(
      catalogSoldByWeight: catalog.soldByWeight,
      catalogSoldBy: catalog.soldBy,
      catalogPluCode: catalog.pluCode,
      catalogMinWeight: catalog.minWeight,
      catalogMaxWeight: catalog.maxWeight,
    );
    expect(listed.soldBy, 'unit');
    expect(shown.soldBy, 'weight');
    expect(shown.pluCode, '24');
    expect(shown.minWeight, 0.05);
    expect(shown.maxWeight, 25);
  });

  test('admin menu keeps a web PLU when the list has sold_by but no code', () {
    final listed = AdminMenuItem.fromJson({
      'id': 7,
      'name': 'Chicken Curry Cut (1 kg)',
      'price': 280,
      'is_available': true,
      'sold_by': 'weight',
    });
    final shown = listed.withCatalogWeighing(
      catalogSoldByWeight: true,
      catalogSoldBy: 'weight',
      catalogPluCode: '24',
      catalogMinWeight: 0.1,
      catalogMaxWeight: 5,
    );
    expect(shown.soldBy, 'weight');
    expect(shown.pluCode, '24');
    expect(shown.minWeight, 0.1);
    expect(shown.maxWeight, 5);
  });

  test('admin menu uses the register when the list still says unit', () {
    final listed = AdminMenuItem.fromJson({
      'id': 7,
      'name': 'Chicken Curry Cut (1 kg)',
      'price': 280,
      'is_available': true,
      'sold_by': 'unit',
    });
    final shown = listed.withCatalogWeighing(
      catalogSoldByWeight: true,
      catalogSoldBy: 'weight',
      catalogPluCode: '24',
      catalogMinWeight: null,
      catalogMaxWeight: null,
    );
    expect(listed.weighingKnown, isTrue);
    expect(shown.soldBy, 'weight');
    expect(shown.pluCode, '24');
  });
}
