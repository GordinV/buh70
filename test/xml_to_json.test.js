'use strict';

const fs = require('fs');
const path = require('path');
const {
    xmlToJson,
    convertInvoice,
    convertInvoiceItem,
    classifyCostObjective,
    extractBpm,
    parseXmlNumber,
    sumXmlField
} = require('../routes/ai/e-arved/xml_to_json');

describe('xml_to_json unit tests', () => {
    test('classifyCostObjective correctly identifies code dimensions and objekt', () => {
        expect(classifyCostObjective('01112')).toBe('kood1'); // Tegevusala (5 digits)
        expect(classifyCostObjective('LE-P')).toBe('kood2');  // Allikas (source)
        expect(classifyCostObjective('RE-AH')).toBe('kood2'); // Allikas (source)
        expect(classifyCostObjective('5500')).toBe('kood5');  // Eelarve artikkel (4 digits)
        expect(classifyCostObjective('800599')).toBe('tp');   // Tehingupartner (6 digits)
        expect(classifyCostObjective('OBJ-01')).toBe('objekt'); // Objekt
        expect(classifyCostObjective('0111201')).toBe('objekt'); // Objekt (7 digits)
        expect(classifyCostObjective({ _: 'OBJ100' })).toBe('objekt'); // Object node
        expect(classifyCostObjective('')).toBe(null);
        expect(classifyCostObjective(null)).toBe(null);
    });

    test('convertInvoiceItem maps fields, classifies accounting entries and preserves original Accounting, JournalEntry, CostObjective arrays', () => {
        const itemEntry = {
            Description: 'Test Product',
            ItemAmount: '2',
            ItemPrice: '50',
            ItemSum: '100',
            ItemTotal: '124',
            VAT: {
                VATRate: '24',
                VATSum: '24'
            },
            ItemReserve: [
                { extensionId: 'eakOppositeAccount', InformationContent: '201000' }
            ],
            Accounting: {
                JournalEntry: [
                    { GeneralLedger: '550002', CostObjective: '5500' },
                    { GeneralLedger: '550002', CostObjective: '01112' },
                    { GeneralLedger: '550002', CostObjective: 'LE-P' },
                    { GeneralLedger: '550002', CostObjective: '800599' },
                    { GeneralLedger: '550002', CostObjective: 'OBJ-TEST' }
                ],
                CostObjective: ['5500', '01112']
            }
        };

        const result = convertInvoiceItem(itemEntry, { nomid: 17748 });
        expect(result.nimetus).toBe('Test Product');
        expect(result.kogus).toBe(2);
        expect(result.hind).toBe(50);
        expect(result.kbmta).toBe(100);
        expect(result.km).toBe('24');
        expect(result.kbm).toBe(24);
        expect(result.summa).toBe(124);
        expect(result.konto).toBe('550002');
        expect(result.kood1).toBe('01112');
        expect(result.kood2).toBe('LE-P');
        expect(result.kood5).toBe('5500');
        expect(result.tp).toBe('800599');
        expect(result.objekt).toBe('OBJ-TEST');
        expect(result.korr_konto).toBeUndefined();
        expect(result.nomid).toBe(17748);

        // Проверка полного массива и оригинальных значений
        expect(Array.isArray(result.JournalEntry)).toBe(true);
        expect(result.JournalEntry.length).toBe(5);
        expect(result.JournalEntry[0]).toEqual({ GeneralLedger: '550002', CostObjective: '5500' });
        expect(Array.isArray(result.CostObjective)).toBe(true);
        expect(result.CostObjective).toEqual(['5500', '01112']);
        expect(Array.isArray(result.Accounting.JournalEntry)).toBe(true);
        expect(Array.isArray(result.Accounting.CostObjective)).toBe(true);
    });

    test('convertInvoice sets asutusid to seller RegNumber and extracts bpm confirmators', () => {
        const mockInvoice = {
            regNumber: '75008427',
            InvoiceParties: {
                SellerParty: {
                    RegNumber: '10127606'
                },
                BuyerParty: {
                    RegNumber: '75008427'
                }
            },
            InvoiceInformation: {
                InvoiceNumber: '48095',
                InvoiceDate: '2026-09-02',
                DueDate: '2026-09-12',
                Extension: [
                    {
                        extensionId: 'eakConfirmationCreator',
                        InformationContent: '48612183747|Anastassia Moldon'
                    },
                    {
                        extensionId: 'eakConfirmation',
                        InformationName: '2019-04-02 08:39:48',
                        InformationContent: '47608105226|Jelena Golubeva|VERIFIED|'
                    }
                ]
            },
            PaymentInfo: {
                PayToAccount: 'EE281010562005465000'
            },
            InvoiceSumGroup: {
                InvoiceSum: '96',
                TotalSum: '119.04',
                VAT: {
                    VATSum: '23.04'
                }
            },
            InvoiceItem: []
        };

        const result = convertInvoice(mockInvoice);
        expect(result.id).toBe(0);
        expect(result.data.asutusid).toBe(10127606);
        expect(result.data.aa).toBe('EE281010562005465000');
        expect(result.data.number).toBe('48095');
        expect(result.data.kpv).toBe('20260902');
        expect(result.data.tahtaeg).toBe('20260912');
        expect(result.data.kbmta).toBe(96);
        expect(result.data.kbm).toBe(23.04);
        expect(result.data.summa).toBe(119.04);
        expect(result.data.rekv_regkood).toBe('75008427');
        expect(Array.isArray(result.data.bpm)).toBe(true);
        expect(result.data.bpm).toEqual([
            { isik: 'Anastassia Moldon', kpv: '2026-09-02', rolli: 'creator' },
            { isik: 'Jelena Golubeva', kpv: '2019-04-02 08:39:48', rolli: 'VERIFIED' }
        ]);
    });

    test('extractBpm extracts and deduplicates confirmators correctly', () => {
        const invoice = {
            InvoiceInformation: {
                InvoiceDate: '2019-04-01',
                Extension: [
                    {
                        extensionId: 'eakConfirmationCreator',
                        InformationContent: '48612183747|Anastassia Moldon'
                    },
                    {
                        extensionId: 'eakConfirmCreator',
                        InformationContent: '48612183747|Anastassia Moldon'
                    },
                    {
                        extensionId: 'eakConfirmation',
                        InformationName: '2019-04-02 08:39:48',
                        InformationContent: '47608105226|Jelena Golubeva|VERIFIED|'
                    },
                    {
                        extensionId: 'eakConfirmation',
                        InformationName: '2019-04-03 09:11:38',
                        InformationContent: '46610172217|Jelena Tõekanina|VERIFIED|'
                    }
                ]
            }
        };

        const bpm = extractBpm(invoice);
        expect(bpm).toEqual([
            { isik: 'Anastassia Moldon', kpv: '2019-04-01', rolli: 'creator' },
            { isik: 'Jelena Golubeva', kpv: '2019-04-02 08:39:48', rolli: 'VERIFIED' },
            { isik: 'Jelena Tõekanina', kpv: '2019-04-03 09:11:38', rolli: 'VERIFIED' }
        ]);
    });

    test('extractBpm handles standard ConfirmationList tags', () => {
        const invoice = {
            InvoiceInformation: {
                InvoiceDate: '2026-01-15'
            },
            ConfirmationList: {
                Confirmation: [
                    {
                        isik: 'Ivan Ivanov',
                        kpv: '2026-01-16 10:00:00',
                        rolli: 'kinnitaja'
                    }
                ]
            }
        };

        const bpm = extractBpm(invoice);
        expect(bpm).toEqual([
            { isik: 'Ivan Ivanov', kpv: '2026-01-16 10:00:00', rolli: 'kinnitaja' }
        ]);
    });

    test('xmlToJson parses XML file fixture and produces expected e_arved.json format', async () => {
        const xmlPath = path.join(__dirname, 'fixtures/sample_e_arved.xml');
        const jsonPath = path.join(__dirname, '../routes/ai/e-arved/e_arved.json');

        const result = await xmlToJson(xmlPath, { outputFile: jsonPath });
        expect(Array.isArray(result)).toBe(true);
        expect(result.length).toBe(2);

        // Первый счет (ARGO ELECTRONICS OÜ)
        expect(result[0].data.asutusid).toBe(10127606);
        expect(result[0].data.number).toBe('48095');
        expect(result[0].data.kpv).toBe('20260902');
        expect(result[0].data.summa).toBe(119.04);
        expect(result[0].data.korr_konto).toBe('201000');
        expect(result[0].data.gridData.length).toBe(2);
        expect(result[0].data.gridData[0].korr_konto).toBeUndefined();
        expect(result[0].data.gridData[1].korr_konto).toBeUndefined();

        // Проверяем сохранение Accounting и JournalEntry
        expect(Array.isArray(result[0].data.gridData[0].JournalEntry)).toBe(true);
        expect(result[0].data.gridData[0].JournalEntry.length).toBe(4);
        expect(result[0].data.gridData[0].JournalEntry[0]).toEqual({
            GeneralLedger: '550002',
            CostObjective: '5500',
            Sum: '74'
        });

        // Второй счет (Telia Eesti AS)
        expect(result[1].data.asutusid).toBe(10234957);
        expect(result[1].data.number).toBe('20260849296993');
        expect(result[1].data.kpv).toBe('20260831');
        expect(result[1].data.summa).toBe(29.51);
        expect(result[1].data.korr_konto).toBe('201000');
        expect(result[1].data.gridData.length).toBe(1);
        expect(result[1].data.gridData[0].hind).toBe(23.8);
        expect(result[1].data.gridData[0].kogus).toBe(1);
        expect(result[1].data.gridData[0].korr_konto).toBeUndefined();
    });

    test('xmlToJson accepts raw XML string directly on input and returns JSON array', async () => {
        const rawXml = fs.readFileSync(path.join(__dirname, 'fixtures/sample_e_arved.xml'), 'utf8');

        // Вызов с передачей XML строки
        const result = await xmlToJson(rawXml);
        expect(Array.isArray(result)).toBe(true);
        expect(result.length).toBe(2);
        expect(result[0].data.asutusid).toBe(10127606);
        expect(result[0].data.korr_konto).toBe('201000');
    });

    test('xml_to_json function can be required directly and handles empty input gracefully', async () => {
        const xml_to_json = require('../routes/ai/e-arved/xml_to_json');
        expect(typeof xml_to_json).toBe('function');

        const emptyResult = await xml_to_json('');
        expect(emptyResult).toEqual([]);

        const nullResult = await xml_to_json(null);
        expect(nullResult).toEqual([]);
    });

    test('parseXmlNumber and sumXmlField handle numbers, strings, xml2js attribute objects and invalid values', () => {
        expect(parseXmlNumber(63.4)).toBe(63.4);
        expect(parseXmlNumber(' 63.40 ')).toBe(63.4);
        expect(parseXmlNumber({ _: '63.4', vatId: 'TAX' })).toBe(63.4);
        expect(parseXmlNumber('0')).toBe(0);
        expect(parseXmlNumber('')).toBeNull();
        expect(parseXmlNumber('   ')).toBeNull();
        expect(parseXmlNumber({ vatId: 'NOTAX' })).toBeNull();
        expect(parseXmlNumber('abc')).toBeNull();
        expect(parseXmlNumber(null)).toBeNull();
        expect(parseXmlNumber(undefined)).toBeNull();

        expect(sumXmlField([
            { VATSum: '0.1' },
            { VATSum: { _: '0.2', vatId: 'TAX' } }
        ], 'VATSum')).toBe(0.3);
        expect(sumXmlField({ SumBeforeVAT: '63.4' }, 'SumBeforeVAT')).toBe(63.4);
        expect(sumXmlField([{ VATSum: '' }, { VATSum: null }], 'VATSum')).toBeNull();
    });

    test('convertInvoiceItem maps sum_before_vat (case 2608675 without ItemPrice/ItemAmount) and sets null when absent', () => {
        // Реальный кейс 2608675: без ItemPrice и без ItemAmount
        const itemWithDiscount = {
            Description: 'Teenus soodustusega (arve 2608675)',
            ItemSum: '66.73',
            ItemTotal: '78.62',
            VAT: {
                VATRate: '24',
                SumBeforeVAT: '63.4',
                VATSum: '15.22'
            }
        };

        const resWith = convertInvoiceItem(itemWithDiscount);
        expect(resWith.kogus).toBe(1);
        expect(resWith.hind).toBe(66.73);
        expect(resWith.kbmta).toBe(66.73);
        expect(resWith.sum_before_vat).toBe(63.4);
        expect(resWith.SumBeforeVAT).toBeUndefined();
        expect(resWith.kbm).toBe(15.22);
        expect(resWith.km).toBe('24');
        expect(resWith.summa).toBe(78.62);
        expect(resWith.soodus).toBe(0);

        const itemWithoutSumBeforeVat = {
            Description: 'Tavaline teenus',
            ItemAmount: '1',
            ItemPrice: '100',
            ItemSum: '100',
            ItemTotal: '124',
            VAT: {
                VATRate: '24',
                VATSum: '24'
            }
        };

        const resWithout = convertInvoiceItem(itemWithoutSumBeforeVat);
        expect(resWithout.sum_before_vat).toBeNull();
        expect(resWithout.SumBeforeVAT).toBeUndefined();
        expect(resWithout.soodus).toBe(0);
    });

    test('convertInvoiceItem computes kbmta from ItemPrice * kogus when ItemSum is absent, and falls back to sum_before_vat only when both are absent', () => {
        const itemWithPriceNoSum = {
            Description: 'Teenus ItemPrice ilma ItemSum',
            ItemAmount: '2',
            ItemPrice: '33.365',
            ItemTotal: '78.62',
            VAT: {
                VATRate: '24',
                SumBeforeVAT: '63.4',
                VATSum: '15.22'
            }
        };

        const resWithPrice = convertInvoiceItem(itemWithPriceNoSum);
        expect(resWithPrice.kogus).toBe(2);
        expect(resWithPrice.hind).toBe(33.365);
        expect(resWithPrice.kbmta).toBe(66.73);
        expect(resWithPrice.sum_before_vat).toBe(63.4);
        expect(resWithPrice.SumBeforeVAT).toBeUndefined();

        const itemWithoutSumAndPrice = {
            Description: 'Teenus ilma ItemSum ja ItemPrice',
            ItemTotal: '78.62',
            VAT: {
                VATRate: '24',
                SumBeforeVAT: '63.4',
                VATSum: '15.22'
            }
        };

        const resFallback = convertInvoiceItem(itemWithoutSumAndPrice);
        expect(resFallback.kogus).toBe(1);
        expect(resFallback.kbmta).toBe(63.4);
        expect(resFallback.hind).toBe(63.4);
        expect(resFallback.sum_before_vat).toBe(63.4);
    });

    test('convertInvoiceItem handles array and xml2js attribute objects in item.VAT', () => {
        const itemWithVatArray = {
            Description: 'Mitme KM-reaga teenus',
            ItemSum: '66.73',
            ItemTotal: '78.62',
            VAT: [
                {
                    VATRate: '',
                    SumBeforeVAT: { _: '10.00', vatId: 'NOTAX' },
                    VATSum: { _: '0.00', vatId: 'NOTAX' }
                },
                {
                    VATRate: { _: '24', vatId: 'TAX' },
                    SumBeforeVAT: { _: '53.40', vatId: 'TAX' },
                    VATSum: { _: '15.22', vatId: 'TAX' }
                }
            ]
        };

        const res = convertInvoiceItem(itemWithVatArray);
        expect(res.sum_before_vat).toBe(63.4);
        expect(res.kbm).toBe(15.22);
        expect(res.km).toBe('24');
        expect(res.kbmta).toBe(66.73);
        expect(res.hind).toBe(66.73);
        expect(res.SumBeforeVAT).toBeUndefined();
    });

    test('convertInvoice sums VAT array in InvoiceSumGroup (case 2608675: 0% and 24%) and supports TotalVATSum extension fallback only in InvoiceSumGroup', () => {
        const invoiceWithVatArray = {
            InvoiceParties: {
                SellerParty: { RegNumber: '10127606' },
                BuyerParty: { RegNumber: '75008427' }
            },
            InvoiceInformation: {
                InvoiceNumber: '2608675',
                InvoiceDate: '2026-09-10'
            },
            InvoiceSumGroup: {
                InvoiceSum: '63.4',
                TotalSum: '78.62',
                VAT: [
                    { VATRate: '0', SumBeforeVAT: '0', VATSum: '0' },
                    { VATRate: '24', SumBeforeVAT: '63.4', VATSum: '15.22' }
                ]
            },
            InvoiceItem: {
                ItemEntry: {
                    Description: 'Kaup 2608675',
                    ItemSum: '66.73',
                    ItemTotal: '78.62',
                    VAT: {
                        VATRate: '24',
                        SumBeforeVAT: '63.4',
                        VATSum: '15.22'
                    }
                }
            }
        };

        const result = convertInvoice(invoiceWithVatArray);
        expect(result.data.kbmta).toBe(63.4);
        expect(result.data.kbm).toBe(15.22);
        expect(result.data.summa).toBe(78.62);
        expect(result.data.gridData[0].sum_before_vat).toBe(63.4);
        expect(result.data.gridData[0].SumBeforeVAT).toBeUndefined();
        expect(result.data.gridData[0].kbmta).toBe(66.73);
        expect(result.data.gridData[0].hind).toBe(66.73);
        expect(result.data.gridData[0].kogus).toBe(1);
        expect(result.data.gridData[0].soodus).toBe(0);

        // Fallback на Extension[@extensionId='TotalVATSum'] в InvoiceSumGroup при отсутствии VATSum
        const invoiceWithExtensionFallback = {
            InvoiceParties: {
                SellerParty: { RegNumber: '10127606' },
                BuyerParty: { RegNumber: '75008427' }
            },
            InvoiceInformation: {
                InvoiceNumber: '2608675-EXT',
                InvoiceDate: '2026-09-10'
            },
            InvoiceSumGroup: {
                InvoiceSum: '63.4',
                TotalSum: '78.62',
                VAT: [
                    { VATRate: '0', SumBeforeVAT: '0' },
                    { VATRate: '24', SumBeforeVAT: '63.4' }
                ],
                Extension: {
                    extensionId: 'TotalVATSum',
                    InformationContent: '15.22'
                }
            },
            InvoiceItem: []
        };

        const fallbackResult = convertInvoice(invoiceWithExtensionFallback);
        expect(fallbackResult.data.kbm).toBe(15.22);

        // Extension[@extensionId='TotalVATSum'] вне InvoiceSumGroup (в InvoiceInformation или Invoice) не должен учитываться
        const invoiceWithExternalExtension = {
            InvoiceParties: {
                SellerParty: { RegNumber: '10127606' },
                BuyerParty: { RegNumber: '75008427' }
            },
            InvoiceInformation: {
                InvoiceNumber: '2608675-EXT-IGNORED',
                InvoiceDate: '2026-09-10',
                Extension: {
                    extensionId: 'TotalVATSum',
                    InformationContent: '15.22'
                }
            },
            Extension: {
                extensionId: 'TotalVATSum',
                InformationContent: '15.22'
            },
            InvoiceSumGroup: {
                InvoiceSum: '63.4',
                TotalSum: '78.62',
                VAT: [
                    { VATRate: '0', SumBeforeVAT: '0' }
                ]
            },
            InvoiceItem: []
        };

        const externalExtResult = convertInvoice(invoiceWithExternalExtension);
        expect(externalExtResult.data.kbm).toBe(0);
    });

    test('xmlToJson parses real case 2608675 XML (no ItemPrice/ItemAmount, multiple VAT nodes, SumBeforeVAT with attributes)', async () => {
        const xml = `<?xml version="1.0" encoding="UTF-8"?>
<E_Invoice>
  <Invoice>
    <InvoiceParties>
      <SellerParty><RegNumber>10127606</RegNumber></SellerParty>
      <BuyerParty><RegNumber>75008427</RegNumber></BuyerParty>
    </InvoiceParties>
    <InvoiceInformation>
      <InvoiceNumber>2608675</InvoiceNumber>
      <InvoiceDate>2026-09-10</InvoiceDate>
    </InvoiceInformation>
    <InvoiceSumGroup>
      <InvoiceSum>63.40</InvoiceSum>
      <VAT vatId="NOTAX">
        <VATRate>0</VATRate>
        <SumBeforeVAT>0.00</SumBeforeVAT>
        <VATSum>0.00</VATSum>
      </VAT>
      <VAT vatId="TAX">
        <VATRate>24</VATRate>
        <SumBeforeVAT>63.40</SumBeforeVAT>
        <VATSum>15.22</VATSum>
      </VAT>
      <TotalSum>78.62</TotalSum>
    </InvoiceSumGroup>
    <InvoiceItem>
      <InvoiceItemGroup>
        <ItemEntry>
          <Description>Teenus 2608675</Description>
          <ItemSum>66.73</ItemSum>
          <VAT vatId="TAX">
            <SumBeforeVAT currency="EUR">63.4</SumBeforeVAT>
            <VATRate>24</VATRate>
            <VATSum>15.22</VATSum>
          </VAT>
          <ItemTotal>78.62</ItemTotal>
        </ItemEntry>
      </InvoiceItemGroup>
    </InvoiceItem>
  </Invoice>
</E_Invoice>`;

        const res = await xmlToJson(xml);
        expect(res.length).toBe(1);
        expect(res[0].data.kbm).toBe(15.22);
        expect(res[0].data.kbmta).toBe(63.4);
        expect(res[0].data.summa).toBe(78.62);
        expect(res[0].data.gridData[0].sum_before_vat).toBe(63.4);
        expect(res[0].data.gridData[0].SumBeforeVAT).toBeUndefined();
        expect(res[0].data.gridData[0].kbmta).toBe(66.73);
        expect(res[0].data.gridData[0].hind).toBe(66.73);
        expect(res[0].data.gridData[0].kogus).toBe(1);
        expect(res[0].data.gridData[0].soodus).toBe(0);
    });
});
