// Simulasi end-to-end seluruh kondisi cetakan Void & Meja Titipan:
// 1. Void item meja tamu (printVoidToKitchen=ON): Kasir + Dapur/Bar sesuai kategori + Checker.
// 2. Void item meja tamu (printVoidToKitchen=OFF): hanya Kasir, Dapur/Bar & Checker tidak cetak.
// 3. Titip Meja (parkItem) & Ambil Titipan (pullHeldItem) saat printTitipanToChecker ON/OFF.
// 4. Void / Waste Meja Titipan: cetak slip VOID TITIPAN di Kasir, tidak cetak batal ke Dapur/Bar.
// 5. Void Transaksi Lunas (voidPaidOrder): cetak slip VOID TRANSAKSI di Kasir.
// 6. Struk Tutup Kasir & Cetak Ulang: selalu cetak ringkasan + rincian per baris (meski titipan sudah kosong saat tutup).
// 7. Struk Tutup Kasir saat shift bersih (0 void, 0 titipan): tetap mencetak baris 0 eksplisit.
// 8. Struk Ringkasan Kasir Station ("Selesai Kerja"): ikut mencetak Void & Titipan sesi.
// 9. Rollback atomik: jika outbox sync_queue gagal, log lokal titipan & cetakan tidak bocor.
// 10. Pengaturan Cetakan UI: toggle switch Dapur/Bar & Checker tersimpan di PrintOptionsService.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_resto/database/database.dart';
import 'package:pos_resto/models/models.dart';
import 'package:pos_resto/repositories/cashier_repository.dart';
import 'package:pos_resto/repositories/order_repository.dart';
import 'package:pos_resto/repositories/product_repository.dart';
import 'package:pos_resto/screens/settings/printer_settings_screen.dart';
import 'package:pos_resto/services/outlet_service.dart';
import 'package:pos_resto/services/print_options_service.dart';
import 'package:pos_resto/services/print_queue_service.dart';
import 'package:pos_resto/services/printer_service.dart';
import 'package:pos_resto/services/receipt_builder.dart';
import 'package:pos_resto/utils/ulid.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Directory testDir;
  late Database db;
  late OrderRepository orders;
  late CashierRepository cashier;
  late ProductRepository products;
  late Product nasiGoreng;
  late Product esTeh;
  late Category catFood;
  late Category catDrink;

  // 4 mock TCP printers (Kasir, Dapur, Bar, Checker)
  late ServerSocket srvCashier;
  late ServerSocket srvKitchen;
  late ServerSocket srvBar;
  late ServerSocket srvChecker;
  late PrinterDevice prCashier;
  late PrinterDevice prKitchen;
  late PrinterDevice prBar;
  late PrinterDevice prChecker;

  final receivedByAddr = <String, List<String>>{};

  Future<ServerSocket> bindMockPrinter(String tag) async {
    final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final addr = '127.0.0.1:${srv.port}';
    receivedByAddr[addr] = [];
    srv.listen((socket) {
      final chunks = <int>[];
      socket.listen(
        chunks.addAll,
        onDone: () {
          receivedByAddr[addr]!
              .add(utf8.decode(chunks, allowMalformed: true));
        },
      );
    });
    return srv;
  }

  Future<List<Map<String, Object?>>> allPrintJobs() async =>
      db.query('kitchen_print_jobs', orderBy: 'created_at ASC, rowid ASC');

  String decodeJob(Map<String, Object?> row) =>
      utf8.decode((row['payload'] as List<int>), allowMalformed: true);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    testDir = await Directory.systemTemp.createTemp('pos_void_titipan_print_');
    databaseFactory.setDatabasesPath(testDir.path);
    await AppDatabase.instance.close();

    srvCashier = await bindMockPrinter('cashier');
    srvKitchen = await bindMockPrinter('kitchen');
    srvBar = await bindMockPrinter('bar');
    srvChecker = await bindMockPrinter('checker');

    db = await AppDatabase.instance.database;
    orders = OrderRepository();
    cashier = CashierRepository();
    products = ProductRepository();
  });

  tearDownAll(() async {
    PrintQueueService.instance.stop();
    await srvCashier.close();
    await srvKitchen.close();
    await srvBar.close();
    await srvChecker.close();
    await AppDatabase.instance.close();
    if (await testDir.exists()) await testDir.delete(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await OutletService().saveOutlet(const OutletInfo(name: 'Outlet Simulasi'));
    await PrintOptionsService.instance.save(const PrintOptions(
      printVoidToKitchen: true,
      printTitipanToChecker: true,
    ));

    for (final t in [
      'kitchen_print_jobs',
      'order_item_titipan_logs',
      'order_item_voids',
      'order_additional_charges',
      'transaction_items',
      'order_items',
      'payments',
      'transactions',
      'orders',
      'cashier_cash_movements',
      'cashier_shifts',
      'sync_queue',
      'products',
      'categories',
      'tables',
    ]) {
      await db.delete(t);
    }
    for (final list in receivedByAddr.values) {
      list.clear();
    }

    for (final n in ['1', '2', '3', '4']) {
      await db.insert('tables', {
        'id': Ulid.generate(),
        'table_number': n,
        'capacity': 4,
        'status': 'available',
      });
    }

    catFood = await products.createCategory(name: 'Makanan');
    catDrink = await products.createCategory(name: 'Minuman');
    nasiGoreng = await products.createProduct(
      name: 'Nasi Goreng Spesial',
      price: 35000,
      categoryId: catFood.id,
    );
    esTeh = await products.createProduct(
      name: 'Es Teh Manis',
      price: 12000,
      categoryId: catDrink.id,
    );

    prCashier = PrinterDevice(
      name: 'Kasir Utama',
      address: '127.0.0.1:${srvCashier.port}',
      type: PrinterType.lan,
      roles: const {PrinterRole.cashier},
      paperCols: 48,
    );
    prKitchen = PrinterDevice(
      name: 'Dapur',
      address: '127.0.0.1:${srvKitchen.port}',
      type: PrinterType.lan,
      categoryIds: {catFood.id},
      paperCols: 48,
    );
    prBar = PrinterDevice(
      name: 'Bar',
      address: '127.0.0.1:${srvBar.port}',
      type: PrinterType.lan,
      categoryIds: {catDrink.id},
      paperCols: 48,
    );
    prChecker = PrinterDevice(
      name: 'Checker',
      address: '127.0.0.1:${srvChecker.port}',
      type: PrinterType.lan,
      roles: const {PrinterRole.checker},
      paperCols: 48,
    );

    final ps = PrinterService();
    await ps.savePrinter(prCashier);
    await ps.savePrinter(prKitchen);
    await ps.savePrinter(prBar);
    await ps.savePrinter(prChecker);
  });

  test('1. Void item meja tamu (opsi Dapur/Bar ON) mencetak Kasir + Dapur/Bar sesuai kategori + Checker',
      () async {
    final o1 = await orders.createOrder(
      tableNumber: '1',
      items: [
        OrderItemInput(productId: nasiGoreng.id, qty: 2),
        OrderItemInput(productId: esTeh.id, qty: 1),
      ],
    );
    await db.delete('kitchen_print_jobs'); // bersihkan tiket masak awal

    final items = await orders.getOrderItems(o1.id);
    final foodItem = items.firstWhere((i) => i.productId == nasiGoreng.id);
    final drinkItem = items.firstWhere((i) => i.productId == esTeh.id);

    // Void 1x Nasi Goreng (kategori Makanan)
    await orders.voidOrderItem(
      itemId: foodItem.id,
      voidedBy: 'Manager Budi',
      reason: 'Tamu batal 1 porsi',
      qty: 1,
    );

    var jobs = await allPrintJobs();
    final foodAddrs = jobs.map((j) => j['printer_address']).toSet();
    expect(foodAddrs, containsAll([prCashier.address, prKitchen.address, prChecker.address]));
    expect(foodAddrs, isNot(contains(prBar.address)));

    final cashierText = decodeJob(
        jobs.firstWhere((j) => j['printer_address'] == prCashier.address));
    expect(cashierText, contains('VOID ITEM'));
    expect(cashierText, contains('Nasi Goreng Spesial'));
    expect(cashierText, contains('Manager Budi'));
    expect(cashierText, contains('Tamu batal 1 porsi'));
    expect(cashierText, contains('Paraf Manager'));

    final kitchenText = decodeJob(
        jobs.firstWhere((j) => j['printer_address'] == prKitchen.address));
    expect(kitchenText, contains('*** BATAL / VOID ***'));
    expect(kitchenText, contains('DAPUR'));
    expect(kitchenText, contains('MEJA 1'));
    expect(kitchenText, contains('- 1x Nasi Goreng Spesial'));
    expect(kitchenText, contains('JANGAN DIMASAK / DIBUAT'));

    // Void 1x Es Teh (kategori Minuman -> harus ke Kasir + Bar + Checker, bukan Dapur)
    await db.delete('kitchen_print_jobs');
    await orders.voidOrderItem(
      itemId: drinkItem.id,
      voidedBy: 'Manager Budi',
      reason: 'Salah input minuman',
    );
    jobs = await allPrintJobs();
    final drinkAddrs = jobs.map((j) => j['printer_address']).toSet();
    expect(drinkAddrs, containsAll([prCashier.address, prBar.address, prChecker.address]));
    expect(drinkAddrs, isNot(contains(prKitchen.address)));
  });

  test('2. Void item meja tamu (opsi Dapur/Bar OFF) hanya mencetak slip bukti di Kasir',
      () async {
    await PrintOptionsService.instance.save(const PrintOptions(
      printVoidToKitchen: false,
      printTitipanToChecker: true,
    ));

    final o1 = await orders.createOrder(
      tableNumber: '1',
      items: [OrderItemInput(productId: nasiGoreng.id, qty: 1)],
    );
    await db.delete('kitchen_print_jobs');

    final item = (await orders.getOrderItems(o1.id)).single;
    await orders.voidOrderItem(
      itemId: item.id,
      voidedBy: 'Manager Budi',
      reason: 'Salah ketik',
    );

    final jobs = await allPrintJobs();
    expect(jobs, hasLength(1));
    expect(jobs.single['printer_address'], prCashier.address);
    expect(decodeJob(jobs.single), contains('VOID ITEM'));
  });

  test('3. Titip Meja & Ambil Titipan mencetak Kasir + Checker (dan patuh toggle Checker OFF)',
      () async {
    final o2 = await orders.createOrder(
      tableNumber: '2',
      items: [OrderItemInput(productId: nasiGoreng.id, qty: 2)],
    );
    final o3 = await orders.createOrder(
      tableNumber: '3',
      items: [OrderItemInput(productId: esTeh.id, qty: 1)],
    );
    await db.delete('kitchen_print_jobs');

    final item2 = (await orders.getOrderItems(o2.id)).single;
    await orders.parkItem(
      itemId: item2.id,
      qty: 1,
      movedBy: 'Manager Budi',
      reason: 'Tamu batal sebagian',
    );

    var jobs = await allPrintJobs();
    expect(jobs.map((j) => j['printer_address']).toSet(),
        equals({prCashier.address, prChecker.address}));
    final parkCashier = decodeJob(
        jobs.firstWhere((j) => j['printer_address'] == prCashier.address));
    expect(parkCashier, contains('TITIP MEJA'));
    expect(parkCashier, contains('Nasi Goreng Spesial'));
    expect(parkCashier, contains('Tamu batal sebagian'));
    expect(parkCashier, contains('Tidak cetak dapur ulang'));

    // Cek log lokal tersimpan di SQLite
    var titipanLogs = await db.query('order_item_titipan_logs');
    expect(titipanLogs, hasLength(1));
    expect(titipanLogs.single['action'], 'park');

    // Matikan toggle Checker lalu Ambil Titipan -> hanya Kasir yang cetak
    await PrintOptionsService.instance.save(const PrintOptions(
      printVoidToKitchen: true,
      printTitipanToChecker: false,
    ));
    await db.delete('kitchen_print_jobs');

    final heldItem = (await orders.getHeldItems()).single;
    await orders.pullHeldItem(
      itemId: heldItem.id,
      targetOrderId: o3.id,
      movedBy: 'Kasir Rina',
    );

    jobs = await allPrintJobs();
    expect(jobs, hasLength(1));
    expect(jobs.single['printer_address'], prCashier.address);
    final pullText = decodeJob(jobs.single);
    expect(pullText, contains('AMBIL TITIPAN'));
    expect(pullText, contains('Kasir Rina'));
    expect(pullText, contains('Nasi Goreng Spesial'));

    titipanLogs = await db.query('order_item_titipan_logs', orderBy: 'performed_at ASC');
    expect(titipanLogs, hasLength(2));
    expect(titipanLogs.last['action'], 'pull');
  });

  test('4. Void/Waste Meja Titipan & 5. Void Transaksi Lunas keduanya tercetak di Kasir',
      () async {
    await cashier.openShift(openedBy: 'Kasir Pagi', openingCash: 100000);

    // Park -> Void Waste
    final o2 = await orders.createOrder(
      tableNumber: '2',
      items: [OrderItemInput(productId: nasiGoreng.id, qty: 1)],
    );
    final item2 = (await orders.getOrderItems(o2.id)).single;
    await orders.parkItem(
      itemId: item2.id,
      movedBy: 'Manager Budi',
      reason: 'Terlanjur dimasak',
    );
    await db.delete('kitchen_print_jobs');

    final held = (await orders.getHeldItems()).single;
    await orders.voidOrderItem(
      itemId: held.id,
      voidedBy: 'Manager Budi',
      reason: 'Dingin tidak layak jual',
    );

    var jobs = await allPrintJobs();
    expect(jobs, hasLength(1));
    expect(jobs.single['printer_address'], prCashier.address);
    final wasteText = decodeJob(jobs.single);
    expect(wasteText, contains('VOID TITIPAN'));
    expect(wasteText, contains('WASTE MEJA TITIPAN'));
    expect(wasteText, contains('Dingin tidak layak jual'));

    // Bayar Meja 4 -> Void Transaksi Lunas
    final o4 = await orders.createOrder(
      tableNumber: '4',
      items: [OrderItemInput(productId: esTeh.id, qty: 2)],
    );
    await orders.processPayment(
      orderId: o4.id,
      paymentMethod: 'cash',
      paidAmount: 24000,
      createdBy: 'Kasir Pagi',
    );
    await db.delete('kitchen_print_jobs');

    await orders.voidPaidOrder(
      orderId: o4.id,
      voidedBy: 'Manager Budi',
      reason: 'Salah metode bayar',
    );

    jobs = await allPrintJobs();
    expect(jobs, hasLength(1));
    expect(jobs.single['printer_address'], prCashier.address);
    final voidOrderText = decodeJob(jobs.single);
    expect(voidOrderText, contains('VOID TRANSAKSI'));
    expect(voidOrderText, contains('Es Teh Manis'));
    expect(voidOrderText, contains('TOTAL VOID'));
    expect(voidOrderText, contains('Salah metode bayar'));
    expect(voidOrderText, contains('Paraf Manager'));
  });

  test('6, 7, 8. Struk Tutup Kasir (ada kejadian & shift bersih 0) + Kasir Station mencetak lengkap',
      () async {
    final shiftStart = DateTime.now().subtract(const Duration(minutes: 1));
    final shift = await cashier.openShift(openedBy: 'Kasir Pagi', openingCash: 100000);

    // A) Shift berisi semua kejadian: Void Item, Titip Meja, Ambil Titipan, Void Waste Titipan, Void Order
    final o1 = await orders.createOrder(
      tableNumber: '1',
      items: [
        OrderItemInput(productId: nasiGoreng.id, qty: 2),
        OrderItemInput(productId: esTeh.id, qty: 1),
      ],
    );
    final o3 = await orders.createOrder(
      tableNumber: '3',
      items: [OrderItemInput(productId: esTeh.id, qty: 1)],
    );
    final o1Items = await orders.getOrderItems(o1.id);
    final ng = o1Items.firstWhere((i) => i.productId == nasiGoreng.id);
    final teh = o1Items.firstWhere((i) => i.productId == esTeh.id);

    // 1. Void item biasa
    await orders.voidOrderItem(
      itemId: teh.id,
      voidedBy: 'Manager Budi',
      reason: 'Es terlalu banyak',
    );
    // 2. Titip 1x Nasi Goreng -> lalu ambil ke Meja 3
    await orders.parkItem(
      itemId: ng.id,
      qty: 1,
      movedBy: 'Manager Budi',
      reason: 'Kelebihan porsi',
    );
    final held1 = (await orders.getHeldItems()).single;
    await orders.pullHeldItem(
      itemId: held1.id,
      targetOrderId: o3.id,
      movedBy: 'Kasir Station',
    );
    // 3. Titip 1x Nasi Goreng sisanya -> lalu Void Waste agar Meja Titipan kosong saat tutup
    final ngRem = (await orders.getOrderItems(o1.id)).single;
    await orders.parkItem(
      itemId: ngRem.id,
      movedBy: 'Manager Budi',
      reason: 'Tamu pulang',
    );
    final held2 = (await orders.getHeldItems()).single;
    await orders.voidOrderItem(
      itemId: held2.id,
      voidedBy: 'Manager Budi',
      reason: 'Sudah dingin',
    );
    // 4. Bayar Meja 3 lalu void order lunas
    await orders.processPayment(
      orderId: o3.id,
      paymentMethod: 'cash',
      paidAmount: 47000,
      createdBy: 'Kasir Station',
    );
    await orders.voidPaidOrder(
      orderId: o3.id,
      voidedBy: 'Manager Budi',
      reason: 'Double bill',
    );

    // Cek struk Kasir Station "Selesai Kerja" sebelum tutup shift
    final sessionSummary = await cashier.getCashierSessionSummary(
        'Kasir Station', shiftStart.toIso8601String());
    final sessionBytes = const ReceiptBuilder(paperWidth: 48).buildCashierSession(
      outletName: 'Outlet Simulasi',
      cashierName: 'Kasir Station',
      loginAt: shiftStart,
      endAt: DateTime.now(),
      summary: sessionSummary,
    );
    final sessionText = utf8.decode(sessionBytes, allowMalformed: true);
    expect(sessionText, contains('VOID & TITIPAN (SESI INI)'));
    expect(sessionText, contains('Void Order (1)'));
    expect(sessionText, contains('Void Item (1)'));
    expect(sessionText, contains('Void Titipan (1)'));
    expect(sessionText, contains('Titip Meja (2)'));
    expect(sessionText, contains('Ambil Titipan (1)'));
    expect(sessionText, contains('RINCIAN VOID ORDER'));
    expect(sessionText, contains('RINCIAN VOID ITEM / WASTE'));
    expect(sessionText, contains('RINCIAN TITIP MEJA'));

    // Tutup shift -> frozen report & struk tutup kasir wajib memuat SEMUA meski Sisa Titipan = 0!
    await cashier.closeShift(
      shiftId: shift.id,
      closedBy: 'Kasir Pagi',
      closingCash: 100000,
    );
    final closing = await cashier.getClosingReport(shift.id);
    expect(closing.frozen, isTrue);
    final r = closing.report;
    expect(r['void_count'], 1);
    expect(r['void_item_count'], 1);
    expect(r['held_void_count'], 1);
    expect(r['titipan_park_count'], 2);
    expect(r['titipan_pull_count'], 1);
    expect(r['held_count'], 0);

    final closedShift = (await cashier.getShiftById(shift.id))!;
    final shiftBytes = const ReceiptBuilder(paperWidth: 48).buildShiftReport(
      title: 'TUTUP KASIR',
      outletName: 'Outlet Simulasi',
      shift: closedShift,
      report: r,
    );
    final shiftText = utf8.decode(shiftBytes, allowMalformed: true);
    expect(shiftText, contains('Void Order (1)'));
    expect(shiftText, contains('Void Item (1)'));
    expect(shiftText, contains('Void Titipan (1)'));
    expect(shiftText, contains('Titip Meja (2)'));
    expect(shiftText, contains('Ambil Titipan (1)'));
    expect(shiftText, contains('Sisa Titipan (0)'));
    expect(shiftText, contains('Double bill'));
    expect(shiftText, contains('Es terlalu banyak'));
    expect(shiftText, contains('Sudah dingin'));
    expect(shiftText, contains('Kelebihan porsi'));
    expect(shiftText, contains('[AMBIL Titipan->3]'));

    // B) Shift BERSIH (0 void, 0 titipan) -> blok VOID & TITIPAN tetap tercetak dengan nilai 0
    final cleanShift = await cashier.openShift(openedBy: 'Kasir Sore', openingCash: 50000);
    await cashier.closeShift(
      shiftId: cleanShift.id,
      closedBy: 'Kasir Sore',
      closingCash: 50000,
    );
    final cleanClosing = await cashier.getClosingReport(cleanShift.id);
    final cleanBytes = const ReceiptBuilder(paperWidth: 48).buildShiftReport(
      title: 'TUTUP KASIR',
      outletName: 'Outlet Simulasi',
      shift: (await cashier.getShiftById(cleanShift.id))!,
      report: cleanClosing.report,
    );
    final cleanText = utf8.decode(cleanBytes, allowMalformed: true);
    expect(cleanText, contains('DISKON / KOMPLIMEN / VOID / TITIPAN'));
    expect(cleanText, contains('Void Order (0)'));
    expect(cleanText, contains('Void Item (0)'));
    expect(cleanText, contains('Void Titipan (0)'));
    expect(cleanText, contains('Titip Meja (0)'));
    expect(cleanText, contains('Ambil Titipan (0)'));
    expect(cleanText, contains('Sisa Titipan (0)'));
  });

  test('9. Rollback atomik saat outbox titipan gagal tidak membocorkan log lokal maupun cetak',
      () async {
    final o1 = await orders.createOrder(
      tableNumber: '1',
      items: [OrderItemInput(productId: nasiGoreng.id, qty: 1)],
    );
    await db.delete('kitchen_print_jobs');
    final item = (await orders.getOrderItems(o1.id)).single;

    await db.execute('''
      CREATE TRIGGER fail_titipan_sim
      BEFORE INSERT ON sync_queue
      WHEN NEW.entity_type = 'order_item_titipan'
      BEGIN SELECT RAISE(ABORT, 'simulated failure'); END
    ''');

    try {
      await expectLater(
        orders.parkItem(itemId: item.id, movedBy: 'Manager', reason: 'Tes'),
        throwsException,
      );
    } finally {
      await db.execute('DROP TRIGGER IF EXISTS fail_titipan_sim');
    }

    expect(await db.query('order_item_titipan_logs'), isEmpty);
    expect(await allPrintJobs(), isEmpty);
  });

  testWidgets('10. Pengaturan Cetakan menampilkan & menyimpan opsi cetak void Dapur/Bar dan Checker',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(home: PrinterSettingsScreen()));
    await tester.pumpAndSettle();

    expect(find.text('Cetakan Void & Titip Meja'), findsOneWidget);
    expect(find.text('Cetak Void Item ke Dapur / Bar'), findsOneWidget);
    expect(find.text('Cetak Slip Titip/Ambil ke Checker'), findsOneWidget);

    final swKitchen = find.byKey(const Key('switch_print_void_kitchen'));
    final swChecker = find.byKey(const Key('switch_print_titipan_checker'));
    expect(tester.widget<Switch>(swKitchen).value, isTrue);
    expect(tester.widget<Switch>(swChecker).value, isTrue);

    await tester.ensureVisible(swKitchen);
    await tester.tap(swKitchen);
    await tester.pumpAndSettle();
    await tester.ensureVisible(swChecker);
    await tester.tap(swChecker);
    await tester.pumpAndSettle();

    final saved = await PrintOptionsService.instance.load();
    expect(saved.printVoidToKitchen, isFalse);
    expect(saved.printTitipanToChecker, isFalse);
  });
}
