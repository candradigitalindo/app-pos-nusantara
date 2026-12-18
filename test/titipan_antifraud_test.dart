// Uji anti-fraud Meja Titipan & alur tutup kasir / tukar shift:
// 1. Order Meja Titipan (is_holding=1) tidak bocor di listOrders/getRecentPaidOrders
//    dan ditolak bila diproses langsung (bayar/split/diskon/kompliment/pindah/gabung/tambah).
// 2. parkItem, pullHeldItem, voidOrderItem atomik dengan outbox sync_queue (rollback bila
//    outbox gagal) dan parkItem menyimpan reason.
// 3. Void item di Meja Titipan tercatat di order_item_voids lokal, muncul di laporan shift
//    (held_void_count/total + void_item_details) dan tercetak di struk tutup kasir.
// 4. handoverShift (Tukar Shift) diblokir jika Meja Titipan masih berisi, namun tetap
//    membolehkan meja tamu aktif yang sedang makan.
// 5. pullHeldItem menolak item yang sudah >12 jam di Titipan (wajib Void waste) dan menolak
//    target order is_holding=1.
// 6. Backdoor PIN bersama '1234' dihapus: hanya PIN akun aktif admin/manager/svp yang sah,
//    dan diskon wajib PIN manager.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_resto/controllers/cashier_controller.dart';
import 'package:pos_resto/database/database.dart';
import 'package:pos_resto/models/models.dart';
import 'package:pos_resto/repositories/cashier_repository.dart';
import 'package:pos_resto/repositories/order_repository.dart';
import 'package:pos_resto/repositories/product_repository.dart';
import 'package:pos_resto/services/auth_service.dart';
import 'package:pos_resto/services/receipt_builder.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late Database db;
  final orders = OrderRepository();
  final cashier = CashierRepository();
  late Product nasiGoreng;
  late Product esTeh;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('titipan_antifraud_');
    databaseFactory.setDatabasesPath(directory.path);
    await AppDatabase.instance.close();
    db = await AppDatabase.instance.database;

    nasiGoreng = await ProductRepository()
        .createProduct(name: 'Nasi Goreng Spesial', price: 45000);
    esTeh =
        await ProductRepository().createProduct(name: 'Es Teh', price: 15000);
  });

  tearDownAll(() async {
    await AppDatabase.instance.close();
    await directory.delete(recursive: true);
  });

  setUp(() async {
    await db.delete('order_item_voids');
    await db.delete('order_additional_charges');
    await db.delete('payments');
    await db.delete('transaction_items');
    await db.delete('transactions');
    await db.delete('order_items');
    await db.delete('orders');
    await db.delete('sync_queue');
    await db.delete('cashier_cash_movements');
    await db.delete('cashier_shifts');
  });

  Future<String> getHoldingId() async {
    final rows = await db.query('orders',
        columns: ['id'], where: 'is_holding = 1', limit: 1);
    return rows.single['id'] as String;
  }

  test('Meja Titipan tersembunyi di Transaksi & diblokir dari semua mutasi langsung',
      () async {
    await cashier.openShift(openedBy: 'Kasir A', openingCash: 100000);
    final o1 = await orders.createOrder(
      tableNumber: '1',
      items: [OrderItemInput(productId: nasiGoreng.id, qty: 1)],
    );
    final o2 = await orders.createOrder(
      tableNumber: '2',
      items: [OrderItemInput(productId: esTeh.id, qty: 1)],
    );
    final item1 = (await orders.getOrderItems(o1.id)).single;

    await orders.parkItem(
      itemId: item1.id,
      movedBy: 'Manager Budi',
      reason: 'Tamu salah pesan, sudah dimasak',
    );
    final holdingId = await getHoldingId();

    // 1. listOrders() tidak boleh menampilkan order is_holding=1
    final listed = await orders.listOrders(limit: 50);
    expect(listed.any((o) => o.id == holdingId), isFalse);

    // 2. Semua aksi langsung pada order Meja Titipan wajib ditolak
    await expectLater(
      orders.processPayment(
          orderId: holdingId, paymentMethod: 'cash', paidAmount: 50000),
      throwsException,
    );
    await expectLater(
      orders.splitBillPayment(
          orderId: holdingId, amount: 10000, paymentMethod: 'cash'),
      throwsException,
    );
    await expectLater(
      orders.applyDiscount(
          orderId: holdingId, chargeType: 'percentage', value: 100),
      throwsException,
    );
    await expectLater(
      orders.complimentOrder(orderId: holdingId, complimentBy: 'Manager'),
      throwsException,
    );
    await expectLater(
      orders.moveOrderToTable(orderId: holdingId, newTableNumber: '99'),
      throwsException,
    );
    await expectLater(
      orders.mergeOrders(targetOrderId: o2.id, sourceOrderId: holdingId),
      throwsException,
    );
    await expectLater(
      orders.mergeOrders(targetOrderId: holdingId, sourceOrderId: o2.id),
      throwsException,
    );
    await expectLater(
      orders.addItemToOrder(
          orderId: holdingId,
          items: [OrderItemInput(productId: esTeh.id, qty: 1)]),
      throwsException,
    );
    final heldItem = (await orders.getHeldItems()).single;
    await expectLater(
      orders.transferItemsToOrder(itemIds: [heldItem.id], targetOrderId: o2.id),
      throwsException,
    );
    await expectLater(
      orders.pullHeldItem(
          itemId: heldItem.id, targetOrderId: holdingId, movedBy: 'Kasir A'),
      throwsException,
    );

    // 3. Audit park menyimpan alasan (reason) di sync_queue
    final auditRows = await db.query('sync_queue',
        where: "entity_type = 'order_item_titipan'");
    expect(auditRows, hasLength(1));
    final payload =
        jsonDecode(auditRows.single['payload'] as String) as Map<String, dynamic>;
    expect(payload['action'], 'park');
    expect(payload['by'], 'Manager Budi');
    expect(payload['reason'], 'Tamu salah pesan, sudah dimasak');
  });

  test('handoverShift diblokir bila Titipan berisi; void Titipan tampil di laporan & struk',
      () async {
    final shift =
        await cashier.openShift(openedBy: 'Kasir Pagi', openingCash: 50000);
    final o1 = await orders.createOrder(
      tableNumber: '1',
      items: [OrderItemInput(productId: nasiGoreng.id, qty: 1)],
    );
    // Meja 2 tamu aktif sedang makan (boleh tetap terbuka saat tukar shift)
    await orders.createOrder(
      tableNumber: '2',
      items: [OrderItemInput(productId: esTeh.id, qty: 1)],
    );
    final item1 = (await orders.getOrderItems(o1.id)).single;
    await orders.parkItem(
      itemId: item1.id,
      movedBy: 'Manager Budi',
      reason: 'Tamu batal setelah dimasak',
    );

    // Tukar shift wajib ditolak selama Titipan masih berisi!
    await expectLater(
      cashier.handoverShift(
          currentShiftId: shift.id, handoverToUserId: 'Kasir Sore'),
      throwsA(predicate((e) => e.toString().contains('Meja Titipan'))),
    );

    // Manager melakukan Void (waste) item di Titipan
    final held = (await orders.getHeldItems()).single;
    await orders.voidOrderItem(
      itemId: held.id,
      voidedBy: 'Manager Budi',
      reason: 'Tidak terjual sampai tutup shift',
    );

    // Sekarang Meja Titipan kosong → handoverShift berhasil meski Meja 2 masih makan!
    final nextShift = await cashier.handoverShift(
        currentShiftId: shift.id, handoverToUserId: 'Kasir Sore');
    expect(nextShift.previousShiftId, shift.id);

    // Laporan shift lama WAJIB menampilkan held_void_count=1 & held_void_total=45000
    final report = await cashier.getShiftReport(shift.id);
    expect(report['held_void_count'], 1);
    expect(report['held_void_total'], 45000.0);
    expect(report['void_item_count'], 0);
    final details = (report['void_item_details'] as List).cast<Map>();
    expect(details, hasLength(1));
    expect(details.single['is_holding'], isTrue);
    expect(details.single['voided_by'], 'Manager Budi');
    expect(details.single['void_reason'], 'Tidak terjual sampai tutup shift');

    // Struk tutup kasir juga WAJIB mencetak baris Void Titipan (1)
    final closedOld = (await cashier.getShiftById(shift.id))!;
    final bytes = const ReceiptBuilder().buildShiftReport(
      title: 'LAPORAN TUTUP KASIR',
      outletName: 'Nusantara Test',
      shift: closedOld,
      report: report,
      movements: const [],
    );
    final text = utf8.decode(bytes, allowMalformed: true);
    expect(text, contains('Void Titipan (1)'));
  });

  test('pullHeldItem menolak item titipan berusia >12 jam & rollback atomik bila outbox gagal',
      () async {
    await cashier.openShift(openedBy: 'Kasir A', openingCash: 0);
    final o1 = await orders.createOrder(
      tableNumber: '1',
      items: [OrderItemInput(productId: nasiGoreng.id, qty: 1)],
    );
    final o2 = await orders.createOrder(
      tableNumber: '2',
      items: [OrderItemInput(productId: esTeh.id, qty: 1)],
    );
    final item1 = (await orders.getOrderItems(o1.id)).single;

    // Simulasikan kegagalan tulis sync_queue saat parkItem -> mutasi item wajib rollback!
    await db.execute('''
      CREATE TRIGGER fail_titipan_outbox
      BEFORE INSERT ON sync_queue
      WHEN NEW.entity_type = 'order_item_titipan'
      BEGIN SELECT RAISE(ABORT, 'simulated outbox failure'); END
    ''');
    await expectLater(
      orders.parkItem(itemId: item1.id, movedBy: 'Manager', reason: 'uji'),
      throwsA(isA<DatabaseException>()),
    );
    await db.execute('DROP TRIGGER fail_titipan_outbox');
    // Item masih utuh di Meja 1, Titipan kosong!
    expect((await orders.getOrderItems(o1.id)), hasLength(1));
    expect(await orders.getHeldItems(), isEmpty);

    // Park normal
    await orders.parkItem(
        itemId: item1.id, movedBy: 'Manager', reason: 'Salah pesan');
    final held = (await orders.getHeldItems()).single;

    // Mundurkan updated_at 13 jam → pullHeldItem wajib menolak!
    final oldTs = DateTime.now().subtract(const Duration(hours: 13));
    await db.update('order_items', {'updated_at': oldTs.toIso8601String()},
        where: 'id = ?', whereArgs: [held.id]);
    await expectLater(
      orders.pullHeldItem(
          itemId: held.id, targetOrderId: o2.id, movedBy: 'Kasir A'),
      throwsA(predicate((e) => e.toString().contains('12 jam'))),
    );
  });

  test('Backdoor PIN 1234 dihapus & diskon wajib PIN Manager/SVP/Admin',
      () async {
    await cashier.openShift(openedBy: 'Kasir A', openingCash: 0);
    final authService = AuthService();
    // Ganti PIN akun default admin dari 1234 menjadi 9876, dan tambah akun kasir PIN 5555
    await authService.updateUser(
      id: '01HZ0000000000000000000000',
      fullName: 'Manager Sinta',
      role: 'manager',
      newPin: '9876',
    );
    await authService.registerUser(
      username: 'kasir_uji',
      pin: '5555',
      fullName: 'Kasir Uji',
      role: 'cashier',
    );

    final ctrl = CashierController();
    final o = await orders.createOrder(
      tableNumber: '5',
      items: [OrderItemInput(productId: nasiGoreng.id, qty: 1)],
    );
    await ctrl.loadOrderForTable('5');

    // PIN '1234' (eks backdoor default) & PIN kasir biasa '5555' WAJIB ditolak!
    expect(
      await ctrl.applyDiscountToCurrentOrder(
          chargeType: 'percentage', value: 100, pin: '1234', note: 'coba'),
      'invalid_pin',
    );
    expect(
      await ctrl.applyDiscountToCurrentOrder(
          chargeType: 'percentage', value: 100, pin: '5555', note: 'coba'),
      'invalid_pin',
    );

    // PIN Manager asli '9876' diterima & mencatat nama otorisator di discount_note
    expect(
      await ctrl.applyDiscountToCurrentOrder(
          chargeType: 'percentage', value: 20, pin: '9876', note: 'Promo VIP'),
      'ok',
    );
    final updated = (await orders.getOrderById(o.id))!;
    expect(updated.discountNote, '[Otorisasi: Manager Sinta] Promo VIP');
    ctrl.dispose();
  });
}
