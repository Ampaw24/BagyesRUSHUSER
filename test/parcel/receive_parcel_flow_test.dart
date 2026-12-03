import 'dart:async';
import 'dart:io';

import 'package:dartz/dartz.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

import 'package:gopady/core/errors/failure.dart';
import 'package:gopady/core/utils/location_helper.dart';
import 'package:gopady/core/utils/typedefs.dart';
import 'package:gopady/src/parcel/model/parcel.dart';
import 'package:gopady/src/parcel/model/parcel_direction.dart';
import 'package:gopady/src/parcel/model/parcel_photo.dart';
import 'package:gopady/src/parcel/model/parcel_quote.dart';
import 'package:gopady/src/parcel/model/parcel_stop.dart';
import 'package:gopady/src/parcel/repository/parcel_repository.dart';
import 'package:gopady/src/parcel/viewmodel/send_parcel_viewmodel.dart';

const _pickup = LatLng(5.60, -0.19);
const _dropOff = LatLng(5.70, -0.20);

ParcelQuote _quote({
  int id = 1,
  String riderId = '31',
  double total = 30.4,
  Duration validFor = const Duration(minutes: 10),
}) =>
    ParcelQuote.fromJson({
      'delivery_quote_id': id,
      'fee': total - 2,
      'total': total,
      'currency': 'GHS',
      'expires_at': DateTime.now().add(validFor).toIso8601String(),
      'rider': {'id': riderId, 'name': 'Kofi O.'},
    });

class _CreateCall {
  _CreateCall({
    required this.quoteId,
    required this.direction,
    required this.stops,
    required this.pickupAddress,
    required this.contactName,
    required this.contactPhone,
    required this.instructions,
    required this.useWallet,
  });

  final int quoteId;
  final ParcelDirection direction;
  final List<ParcelStop> stops;
  final String pickupAddress;
  final String? contactName;
  final String? contactPhone;
  final String? instructions;
  final bool useWallet;
}

class _Repository extends Fake implements ParcelRepository {
  Either<Failure, List<ParcelQuote>> quotes = Right([_quote()]);
  Either<Failure, Parcel> created = Right(Parcel.fromJson(const {
    'id': 'p_1',
    'direction': 'receive',
    'status': 'pending',
  }));

  /// Per-path upload answers; defaults to a fresh photo id.
  final Map<String, Either<Failure, ParcelPhoto>> uploadAnswers = {};
  final List<String> uploadedPaths = [];
  final List<_CreateCall> createCalls = [];
  int quoteRequests = 0;
  int _nextPhotoId = 100;
  Completer<void>? holdCreate;

  @override
  ResultFuture<List<ParcelQuote>> getParcelQuotes({
    required String pickupAddress,
    required double pickupLatitude,
    required double pickupLongitude,
    required List<ParcelStop> stops,
  }) async {
    quoteRequests++;
    return quotes;
  }

  @override
  ResultFuture<ParcelPhoto> uploadParcelPhoto({required String filePath}) async {
    uploadedPaths.add(filePath);
    return uploadAnswers[filePath] ??
        Right(ParcelPhoto(id: _nextPhotoId++, url: null));
  }

  @override
  ResultFuture<Parcel> createParcel({
    required int deliveryQuoteId,
    required String paymentMethod,
    int? paymentMethodId,
    ParcelDirection direction = ParcelDirection.send,
    required List<ParcelStop> stops,
    required String pickupAddress,
    String? pickupContactName,
    String? pickupContactPhone,
    String? pickupInstructions,
    bool useWallet = false,
  }) async {
    createCalls.add(_CreateCall(
      quoteId: deliveryQuoteId,
      direction: direction,
      stops: stops,
      pickupAddress: pickupAddress,
      contactName: pickupContactName,
      contactPhone: pickupContactPhone,
      instructions: pickupInstructions,
      useWallet: useWallet,
    ));
    await holdCreate?.future;
    return created;
  }
}

Failure _serverFailure(String message, {int status = 422}) =>
    ServerFailure(message: message, statusCode: status, title: 'Error');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Repository repo;
  late SendParcelViewModel vm;

  setUp(() {
    // No cached fix and no GPS: the drop-off starts empty and is picked by
    // hand, so no test depends on the device location.
    LocationHelper.cachedResult = null;
    LocationHelper.acquire = (_) async =>
        const LocationResult(
          status: LocationStatus.permissionDenied,
          position: null,
          address: '',
        );
    repo = _Repository();
    vm = SendParcelViewModel(repo, direction: ParcelDirection.receive);
    addTearDown(vm.dispose);
  });

  tearDown(() => LocationHelper.cachedResult = null);

  Future<void> toPickupStep({String weight = '2'}) async {
    vm.selectPackageType('parcel');
    await vm.advance();
    vm.setWeight(weight);
    await vm.advance();
    expect(vm.state.currentStep, ParcelStep.pickupLocation);
  }

  Future<void> toDeliveryStep({List<int> taggedImages = const []}) async {
    await toPickupStep();
    vm.setPickupLocation(_pickup, 'Osu, Accra');
    vm.setSenderContact(name: 'Yaw Boateng', phone: '0244000003');
    await vm.advance();
    final id = vm.state.deliveryStops.single.id;
    vm.updateDeliveryStop(id, _dropOff, 'Madina, Accra');
    vm.updateDeliveryStopDetails(
      id,
      itemDescription: 'Laptop',
      quantity: 1,
      recipientName: '',
      recipientPhone: '',
      specialInstructions: '',
      selectedImageIndices: taggedImages,
    );
    expect(vm.state.currentStep, ParcelStep.deliveryLocation);
  }

  Future<void> toSummary({List<int> taggedImages = const []}) async {
    await toDeliveryStep(taggedImages: taggedImages);
    await vm.advance(); // quote → riders
    expect(vm.state.currentStep, ParcelStep.availableRiders);
    await vm.advance(); // riders → summary (re-quotes in background)
    await pumpEventQueue();
    expect(vm.state.currentStep, ParcelStep.summary);
  }

  // ── Behaviour that must hold ──────────────────────────────────────────────

  group('receive flow: guards', () {
    test('starts as receive with exactly one drop-off', () {
      expect(vm.state.direction, ParcelDirection.receive);
      expect(vm.state.deliveryStops, hasLength(1));
    });

    test('extra drop-offs cannot be added or removed', () async {
      await toDeliveryStep();
      vm.addDeliveryStop();
      expect(vm.state.deliveryStops, hasLength(1));
      vm.removeDeliveryStop(vm.state.deliveryStops.single.id);
      expect(vm.state.deliveryStops, hasLength(1));
    });

    test('pickup step needs the sender name and a valid Ghana phone',
        () async {
      await toPickupStep();
      vm.setPickupLocation(_pickup, 'Osu, Accra');
      expect(vm.state.canProceed, isFalse, reason: 'no sender yet');

      vm.setSenderContact(name: 'Yaw', phone: '12345');
      expect(vm.state.canProceed, isFalse, reason: 'invalid phone');

      vm.setSenderContact(name: '   ', phone: '0244000003');
      expect(vm.state.canProceed, isFalse, reason: 'blank name');

      vm.setSenderContact(name: 'Yaw', phone: '+233 24 400 0003');
      expect(vm.state.canProceed, isTrue);
    });

    test('recipient fields are optional on the drop-off', () async {
      await toDeliveryStep();
      expect(vm.state.canProceed, isTrue);
    });

    test('an item description is still required', () async {
      await toDeliveryStep();
      vm.updateDeliveryStopDetails(
        vm.state.deliveryStops.single.id,
        itemDescription: '',
        quantity: 1,
        recipientName: '',
        recipientPhone: '',
        specialInstructions: '',
        selectedImageIndices: const [],
      );
      expect(vm.state.canProceed, isFalse);
    });

    test('summary refuses to book before a price is shown', () async {
      await toDeliveryStep();
      repo.quotes = Left(_serverFailure('Nope'));
      await vm.advance();
      expect(vm.state.currentStep, ParcelStep.deliveryLocation);
      expect(await vm.submitParcel(), isFalse);
      expect(repo.createCalls, isEmpty);
    });
  });

  group('receive flow: booking', () {
    test('sends direction, sender contact and no recipient override',
        () async {
      await toSummary();
      vm.setPickupInstructions('   ');

      expect(await vm.submitParcel(), isTrue);

      final call = repo.createCalls.single;
      expect(call.direction, ParcelDirection.receive);
      expect(call.contactName, 'Yaw Boateng');
      expect(call.contactPhone, '0244000003');
      expect(call.instructions, isNull, reason: 'blank → omitted');
      expect(call.stops, hasLength(1));
      final json = call.stops.single.toJson();
      expect(json.containsKey('recipient_name'), isFalse);
      expect(json.containsKey('recipient_phone'), isFalse);
      expect(vm.state.createdParcel?.id, 'p_1');
    });

    test('a booked parcel is never created twice', () async {
      await toSummary();
      await vm.submitParcel();
      expect(await vm.submitParcel(), isTrue);
      expect(repo.createCalls, hasLength(1));
    });

    test('an expired quote is re-quoted; a higher price is not booked',
        () async {
      repo.quotes = Right([_quote(total: 30, validFor: Duration.zero)]);
      await toSummary();
      repo.quotes = Right([_quote(id: 2, total: 45)]);

      expect(await vm.submitParcel(), isFalse);
      expect(repo.createCalls, isEmpty);
      expect(vm.state.submitError, contains('gone up'));
    });

    test('a create failure surfaces the server message and re-quotes',
        () async {
      await toSummary();
      final before = repo.quoteRequests;
      repo.created = Left(_serverFailure('Quote expired'));

      expect(await vm.submitParcel(), isFalse);
      await pumpEventQueue();

      expect(vm.state.submitError, 'Quote expired');
      expect(vm.state.isSubmitting, isFalse);
      expect(repo.quoteRequests, greaterThan(before));
    });

    test('disposing mid-booking does not throw', () async {
      await toSummary();
      repo.holdCreate = Completer<void>();
      final pending = vm.submitParcel();
      vm.dispose();
      // The shared tearDown disposes again — swap in a fresh instance.
      vm = SendParcelViewModel(repo, direction: ParcelDirection.receive);
      repo.holdCreate!.complete();
      await expectLater(pending, completes);
    });
  });

  // ── Defects found in the audit (expected to FAIL until fixed) ─────────────

  group('audit defects', () {
    test('D1 a weight over the 20 kg limit cannot proceed', () async {
      vm.selectPackageType('parcel');
      await vm.advance();
      vm.setWeight('250');
      expect(vm.state.canProceed, isFalse);
    });

    test('D1b a zero or unparsable weight cannot proceed', () async {
      vm.selectPackageType('parcel');
      await vm.advance();
      for (final weight in ['0', '.', '0.0']) {
        vm.setWeight(weight);
        expect(vm.state.canProceed, isFalse, reason: 'weight "$weight"');
      }
    });

    test('D2 removing a photo does not attach a different photo', () async {
      vm.addPackageImages([File('a.jpg'), File('b.jpg')], ['', '']);
      await toSummary(taggedImages: const [0]); // only a.jpg is tagged
      vm.removePackageImage(0); // customer removes a.jpg

      await vm.submitParcel();

      expect(repo.uploadedPaths, isNot(contains('b.jpg')),
          reason: 'b.jpg was never tagged for this stop');
    });

    test('D3 a removed photo is not re-sent from the upload cache', () async {
      vm.addPackageImages([File('a.jpg'), File('b.jpg')], ['', '']);
      await toSummary(taggedImages: const [0, 1]);
      repo.created = Left(_serverFailure('Try again'));
      await vm.submitParcel(); // a.jpg → 100, b.jpg → 101 cached
      final aId = 100;

      vm.removePackageImage(0);
      repo.created = Right(Parcel.fromJson(const {'id': 'p_2'}));
      repo.quotes = Right([_quote()]);
      await vm.submitParcel();

      final photoIds = repo.createCalls.last.stops.single.photoIds ?? [];
      expect(photoIds, isNot(contains(aId)),
          reason: 'a.jpg was removed by the customer');
    });

    test('D4 a failed photo upload does not silently book without it',
        () async {
      vm.addPackageImages([File('a.jpg')], ['']);
      await toSummary(taggedImages: const [0]);
      repo.uploadAnswers['a.jpg'] =
          Left(_serverFailure('Upload failed', status: 500));

      await vm.submitParcel();

      expect(repo.createCalls, isEmpty,
          reason: 'the customer tagged a photo that never reached the server');
    });

    test('D5 the drop-off cannot be the sender\'s own location', () async {
      await toPickupStep();
      vm.setPickupLocation(_pickup, 'Osu, Accra');
      vm.setSenderContact(name: 'Yaw', phone: '0244000003');
      await vm.advance();
      vm.updateDeliveryStop(
          vm.state.deliveryStops.single.id, _pickup, 'Osu, Accra');
      vm.updateDeliveryStopDetails(
        vm.state.deliveryStops.single.id,
        itemDescription: 'Laptop',
        quantity: 1,
        recipientName: '',
        recipientPhone: '',
        specialInstructions: '',
        selectedImageIndices: const [],
      );
      expect(vm.state.canProceed, isFalse);
    });

    test('D6 two overlapping submits create one parcel', () async {
      await toSummary();
      repo.holdCreate = Completer<void>();

      final first = vm.submitParcel();
      final second = vm.submitParcel();
      await pumpEventQueue();
      repo.holdCreate!.complete();
      await Future.wait([first, second]);

      expect(repo.createCalls, hasLength(1));
    });
  });
}
